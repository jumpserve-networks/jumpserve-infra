begin;

create table public.research_uploaded_assessment_runs (
  assessment_id uuid primary key references public.research_skill_sources(id) on delete cascade,
  owner_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'queued' check (status in ('queued', 'running', 'completed', 'failed')),
  requested_at timestamptz not null default now(),
  started_at timestamptz,
  finished_at timestamptz,
  lease_id uuid unique,
  lease_expires_at timestamptz,
  guidance_version_id uuid,
  generator_result_id uuid references public.research_skill_generator_results(id) on delete cascade
);

alter table public.research_uploaded_assessment_runs enable row level security;
revoke all on public.research_uploaded_assessment_runs from public, anon, authenticated, service_role;
grant select on public.research_uploaded_assessment_runs to service_role;
create index research_uploaded_assessment_queue
  on public.research_uploaded_assessment_runs(requested_at, assessment_id) where status = 'queued';

create function public.research_queue_uploaded_assessment(p_owner uuid, p_assessment uuid)
returns text language plpgsql security definer set search_path = '' as $$
declare queued_status text;
begin
  if not exists (select 1 from public.research_skill_sources where id = p_assessment and owner_id = p_owner) then
    return null;
  end if;
  select status into queued_status from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and owner_id = p_owner;
  if found then return queued_status; end if;
  if exists (select 1 from public.research_skill_submissions where id = p_assessment and owner_id = p_owner
      and (completed_at is not null or study_id is not null)) then
    return 'completed';
  end if;
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id)
    values (p_assessment, p_owner) on conflict do nothing;
  select status into queued_status from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and owner_id = p_owner;
  return queued_status;
end
$$;

create function public.research_claim_uploaded_assessment(p_lease uuid, p_guidance uuid)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid)
language plpgsql security definer set search_path = '' as $$
begin
  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = now()
    where r.status = 'running' and r.lease_expires_at <= now();
  return query
    select r.assessment_id, r.owner_id, r.guidance_version_id from public.research_uploaded_assessment_runs r
    where r.lease_id = p_lease and r.status = 'running';
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;

  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r where r.status = 'queued'
      order by r.requested_at, r.assessment_id limit 1 for update skip locked
  )
  update public.research_uploaded_assessment_runs r
    set status = 'running', started_at = now(), lease_id = p_lease, lease_expires_at = now() + interval '2 hours',
        guidance_version_id = p_guidance
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id;
end
$$;

create function public.research_fail_uploaded_assessment(p_assessment uuid, p_lease uuid)
returns void language sql security definer set search_path = '' as $$
  update public.research_uploaded_assessment_runs set status = 'failed', finished_at = now()
    where assessment_id = p_assessment and lease_id = p_lease and status = 'running';
$$;

create function public.research_finish_uploaded_assessment(p_assessment uuid, p_lease uuid, p_hash text, p_bundle jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs;
  result_id uuid;
begin
  -- Follow the assessment submission and deletion lock order.
  perform pg_advisory_xact_lock_shared(hashtextextended('research-autonomy-v1', 0));
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease for update;
  if not found then return null; end if;
  if run.status = 'completed' then
    select id into result_id from public.research_skill_generator_results
      where id = run.generator_result_id and bundle_sha256 = p_hash;
    return result_id;
  end if;
  if run.status <> 'running' or run.lease_expires_at <= now()
      or p_bundle #>> '{skill_instructions,source}' is distinct from 'supabase'
      or p_bundle #>> '{skill_instructions,version_id}' is distinct from run.guidance_version_id::text then
    return null;
  end if;
  perform public.research_skill_save_from_source(run.owner_id, p_hash, p_bundle, p_assessment);
  result_id := public.research_skill_save_generator_result(run.owner_id, p_assessment, p_hash, p_bundle);
  update public.research_uploaded_assessment_runs set status = 'completed', finished_at = now(),
    generator_result_id = result_id where assessment_id = p_assessment;
  return result_id;
end
$$;

revoke all on function public.research_queue_uploaded_assessment(uuid,uuid),
  public.research_claim_uploaded_assessment(uuid,uuid), public.research_fail_uploaded_assessment(uuid,uuid),
  public.research_finish_uploaded_assessment(uuid,uuid,text,jsonb) from public, anon, authenticated;
grant execute on function public.research_queue_uploaded_assessment(uuid,uuid),
  public.research_claim_uploaded_assessment(uuid,uuid), public.research_fail_uploaded_assessment(uuid,uuid),
  public.research_finish_uploaded_assessment(uuid,uuid,text,jsonb) to service_role;

commit;
