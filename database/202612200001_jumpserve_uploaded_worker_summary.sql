begin;

alter table public.research_uploaded_assessment_runs
  add column worker_summary jsonb,
  add column worker_summary_lease_id uuid;

create function public.research_record_uploaded_worker_summary(
  p_assessment uuid, p_lease uuid, p_at timestamptz, p_summary jsonb
)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs;
  received_at timestamptz := clock_timestamp();
begin
  if p_at is null or p_at > received_at or jsonb_typeof(p_summary) is distinct from 'object'
     or pg_column_size(p_summary) > 12000
     or (p_summary->>'at')::timestamptz is distinct from p_at then
    return false;
  end if;

  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease and status = 'running'
      and lease_expires_at > received_at and p_at >= started_at
    for update;
  if not found or run.lease_expires_at <= clock_timestamp() then
    return false;
  end if;

  -- Keep the previous campaign summary during the initial inventory replay of a replacement worker.
  if (run.worker_summary->>'at')::timestamptz >= p_at
     or (run.worker_summary->>'protocol_frozen_at' is not null and p_summary->>'protocol_frozen_at' is null) then
    return true;
  end if;

  update public.research_uploaded_assessment_runs
    set worker_summary = p_summary || jsonb_build_object(
          'claims_identified', coalesce(p_summary->>'claims_identified', worker_summary->>'claims_identified')::integer,
          'claims_identified_at', least((worker_summary->>'claims_identified_at')::timestamptz,
                                         (p_summary->>'claims_identified_at')::timestamptz),
          'protocol_frozen_at', least((worker_summary->>'protocol_frozen_at')::timestamptz,
                                       (p_summary->>'protocol_frozen_at')::timestamptz)
        ),
        worker_summary_lease_id = p_lease
    where assessment_id = p_assessment;
  return true;
end
$$;

revoke all on function public.research_record_uploaded_worker_summary(uuid,uuid,timestamptz,jsonb)
  from public, anon, authenticated;
grant execute on function public.research_record_uploaded_worker_summary(uuid,uuid,timestamptz,jsonb) to service_role;

notify pgrst, 'reload schema';
commit;
