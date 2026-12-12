begin;

alter table public.research_uploaded_assessment_runs
  add column worker_heartbeat_at timestamptz,
  add column worker_activity_kind text,
  add column worker_activity_at timestamptz;

create function public.research_record_uploaded_assessment_telemetry(
  p_assessment uuid, p_lease uuid, p_heartbeat_at timestamptz, p_activity_kind text, p_activity_at timestamptz
)
returns boolean language plpgsql security definer set search_path = '' as $$
declare received_at timestamptz := clock_timestamp();
begin
  if (p_heartbeat_at is null and p_activity_at is null)
     or (p_activity_kind is null) <> (p_activity_at is null)
     or p_activity_kind not in (
       'command_started', 'command_completed', 'file_changed', 'primary_claim_inventory', 'results_collecting'
     )
     or p_heartbeat_at > received_at
     or p_activity_at > received_at then
    return false;
  end if;

  -- Preserve the worker's event times across retries and out-of-order delivery.
  update public.research_uploaded_assessment_runs
    set worker_heartbeat_at = greatest(worker_heartbeat_at, p_heartbeat_at),
        worker_activity_kind = case
          when p_activity_at is not null and (worker_activity_at is null or p_activity_at > worker_activity_at)
          then p_activity_kind else worker_activity_kind end,
        worker_activity_at = greatest(worker_activity_at, p_activity_at)
    where assessment_id = p_assessment and lease_id = p_lease and status = 'running'
      and lease_expires_at > clock_timestamp()
      and (p_heartbeat_at is null or p_heartbeat_at >= started_at)
      and (p_activity_at is null or p_activity_at >= started_at);
  return found;
end
$$;

revoke all on function public.research_record_uploaded_assessment_telemetry(uuid,uuid,timestamptz,text,timestamptz)
  from public, anon, authenticated;
grant execute on function public.research_record_uploaded_assessment_telemetry(uuid,uuid,timestamptz,text,timestamptz)
  to service_role;

notify pgrst, 'reload schema';
commit;
