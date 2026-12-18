begin;

alter table public.research_uploaded_assessment_runs
  add column checkpoint_enabled boolean not null default false,
  add column last_checkpoint_saved_at timestamptz,
  add column checkpoint_status text check (checkpoint_status in ('saved', 'paused', 'recovering')),
  add column experiment_deadline_at timestamptz,
  add column checkpoint_attempt integer not null default 0 check (checkpoint_attempt between 0 and 3);

-- Legacy coordinators never expire or claim work delegated to the resumable runner.
create or replace function public.research_claim_uploaded_assessment(
  p_lease uuid, p_guidance uuid, p_supports_materials boolean, p_supports_experiment_time boolean
)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer)
language plpgsql security definer set search_path = '' as $$
begin
  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = now()
    where r.status = 'running' and not r.checkpoint_enabled and r.lease_expires_at <= now();
  return query
    select r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes
    from public.research_uploaded_assessment_runs r where r.lease_id = p_lease and r.status = 'running'
      and not r.checkpoint_enabled
      and (p_supports_materials or r.supporting_materials is null)
      and (p_supports_experiment_time or r.max_experiment_minutes is null);
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;
  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r where r.status = 'queued'
      and not r.checkpoint_enabled
      and (p_supports_materials or r.supporting_materials is null)
      and (p_supports_experiment_time or r.max_experiment_minutes is null)
      order by r.requested_at, r.assessment_id limit 1 for update skip locked
  )
  update public.research_uploaded_assessment_runs r
    set status = 'running', started_at = now(), guidance_version_id = p_guidance, lease_id = p_lease,
        lease_expires_at = now() + make_interval(mins => coalesce(r.max_experiment_minutes, 60) + 60),
        max_experiment_minutes = case when p_supports_experiment_time then coalesce(r.max_experiment_minutes, 60) end,
        primary_claims_required = r.primary_claims_required or p_supports_experiment_time
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes;
end
$$;

create function public.research_claim_resumable_uploaded_assessment(p_lease uuid, p_guidance uuid)
returns table (
  assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer,
  experiment_deadline_at timestamptz, checkpoint_attempt integer
)
language plpgsql security definer set search_path = '' as $$
declare
  current_time_utc timestamptz := clock_timestamp();
begin
  return query select r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes,
    r.experiment_deadline_at, r.checkpoint_attempt
    from public.research_uploaded_assessment_runs r
    where r.lease_id = p_lease and r.status = 'running' and r.checkpoint_enabled and r.lease_expires_at > current_time_utc;
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;

  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = current_time_utc
    where r.status = 'running' and r.lease_expires_at <= current_time_utc
      and ((r.checkpoint_enabled and r.checkpoint_attempt >= 3) or not r.checkpoint_enabled);

  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r
      where r.status = 'queued' or (
        r.status = 'running' and r.checkpoint_enabled and r.checkpoint_attempt < 3 and r.lease_expires_at <= current_time_utc
      )
      order by (r.status = 'running') desc, r.requested_at, r.assessment_id
      limit 1 for update skip locked
  )
  update public.research_uploaded_assessment_runs r
    set status = 'running', started_at = coalesce(r.started_at, current_time_utc),
        guidance_version_id = coalesce(r.guidance_version_id, p_guidance),
        lease_id = p_lease, lease_expires_at = current_time_utc + interval '3 minutes',
        max_experiment_minutes = coalesce(r.max_experiment_minutes, 60), primary_claims_required = true,
        checkpoint_enabled = true, checkpoint_attempt = r.checkpoint_attempt + 1,
        checkpoint_status = case when r.checkpoint_attempt > 0 then 'recovering' else null end,
        experiment_deadline_at = coalesce(r.experiment_deadline_at,
          current_time_utc + make_interval(mins => coalesce(r.max_experiment_minutes, 60)))
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes,
      r.experiment_deadline_at, r.checkpoint_attempt;
end
$$;

create function public.research_update_uploaded_checkpoint(
  p_assessment uuid, p_lease uuid, p_at timestamptz, p_state text, p_retry boolean
)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  current_time_utc timestamptz := clock_timestamp();
begin
  if (p_state is not null and p_state not in ('saved', 'paused', 'recovering'))
      or (p_at is not null and (p_at > current_time_utc + interval '1 minute' or p_state is distinct from 'saved')) then
    return false;
  end if;
  update public.research_uploaded_assessment_runs r
    set last_checkpoint_saved_at = greatest(r.last_checkpoint_saved_at, p_at),
        checkpoint_status = coalesce(p_state, r.checkpoint_status),
        lease_expires_at = current_time_utc + case when p_retry then interval '75 seconds' else interval '3 minutes' end
    where r.assessment_id = p_assessment and r.lease_id = p_lease
      and r.status = 'running' and r.checkpoint_enabled and r.lease_expires_at > current_time_utc;
  return found;
end
$$;

revoke all on function public.research_claim_resumable_uploaded_assessment(uuid, uuid),
  public.research_update_uploaded_checkpoint(uuid, uuid, timestamptz, text, boolean) from public, anon, authenticated;
grant execute on function public.research_claim_resumable_uploaded_assessment(uuid, uuid),
  public.research_update_uploaded_checkpoint(uuid, uuid, timestamptz, text, boolean) to service_role;

notify pgrst, 'reload schema';
commit;
