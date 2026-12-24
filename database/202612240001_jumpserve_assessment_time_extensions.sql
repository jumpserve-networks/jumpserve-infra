begin;

alter table public.research_uploaded_assessment_runs
  drop constraint research_uploaded_assessment_runs_status_check,
  add constraint research_uploaded_assessment_runs_status_check
    check (status in ('queued', 'running', 'awaiting_extension', 'completed', 'failed')),
  add column experiment_extension_requested_at timestamptz,
  add column experiment_extension_minutes integer
    check (experiment_extension_minutes between 0 and 2880);

create function public.research_request_uploaded_assessment_extension(p_assessment uuid, p_lease uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  requested timestamptz := clock_timestamp();
begin
  update public.research_uploaded_assessment_runs r
    set status = 'awaiting_extension', experiment_extension_requested_at = requested,
        experiment_extension_minutes = null, lease_expires_at = null
    where r.assessment_id = p_assessment and r.lease_id = p_lease
      and r.status = 'running' and r.checkpoint_enabled and r.lease_expires_at > requested
      and r.experiment_extension_minutes is distinct from 0
      and r.last_checkpoint_saved_at is not null and r.max_experiment_minutes < 2880;
  if found then return true; end if;
  -- A retry after an unconfirmed response must return the same request.
  return exists (select 1 from public.research_uploaded_assessment_runs r
    where r.assessment_id = p_assessment and r.lease_id = p_lease and r.status = 'awaiting_extension');
end
$$;

create function public.research_answer_uploaded_assessment_extension(
  p_owner uuid, p_assessment uuid, p_requested_at timestamptz, p_additional_minutes integer
)
returns text language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs;
begin
  if p_additional_minutes is null or p_additional_minutes not between 0 and 2880 then
    return 'invalid_time';
  end if;
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and owner_id = p_owner for update;
  if not found then return null; end if;
  if p_requested_at is null or run.experiment_extension_requested_at is distinct from p_requested_at then
    return 'unavailable';
  end if;
  if run.experiment_extension_minutes = p_additional_minutes then return 'accepted'; end if;
  if run.status <> 'awaiting_extension' or run.experiment_extension_minutes is not null then
    return 'unavailable';
  end if;
  if run.max_experiment_minutes + p_additional_minutes > 2880 then return 'invalid_time'; end if;

  update public.research_uploaded_assessment_runs
    set status = 'queued', finished_at = null, lease_id = null,
        worker_heartbeat_at = null, worker_activity_kind = null, worker_activity_at = null, milestones = '{}',
        checkpoint_status = 'recovering', experiment_extension_minutes = p_additional_minutes,
        max_experiment_minutes = max_experiment_minutes + p_additional_minutes
    where assessment_id = p_assessment;
  return 'accepted';
end
$$;

create function public.research_claim_resumable_uploaded_assessment(
  p_lease uuid, p_guidance uuid, p_supports_extensions boolean
)
returns table (
  assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer,
  experiment_deadline_at timestamptz, checkpoint_attempt integer, experiment_extension_minutes integer
)
language plpgsql security definer set search_path = '' as $$
declare
  current_time_utc timestamptz := clock_timestamp();
begin
  return query select r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes,
    r.experiment_deadline_at, r.checkpoint_attempt, r.experiment_extension_minutes
    from public.research_uploaded_assessment_runs r
    where r.lease_id = p_lease and r.status = 'running' and r.checkpoint_enabled and r.lease_expires_at > current_time_utc
      and (p_supports_extensions or r.experiment_extension_requested_at is null);
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;

  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = current_time_utc
    where r.status = 'running' and r.lease_expires_at <= current_time_utc
      and (p_supports_extensions or r.experiment_extension_requested_at is null)
      and ((r.checkpoint_enabled and r.checkpoint_attempt >= 3) or not r.checkpoint_enabled);

  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r
      where (p_supports_extensions or r.experiment_extension_requested_at is null)
      and (r.status = 'queued' or (
        r.status = 'running' and r.checkpoint_enabled and r.checkpoint_attempt < 3 and r.lease_expires_at <= current_time_utc
      ))
      order by (r.status = 'running') desc, coalesce(r.experiment_extension_requested_at, r.requested_at), r.assessment_id
      limit 1 for update skip locked
  )
  update public.research_uploaded_assessment_runs r
    set status = 'running', started_at = coalesce(r.started_at, current_time_utc),
        guidance_version_id = coalesce(r.guidance_version_id, p_guidance),
        lease_id = p_lease, lease_expires_at = current_time_utc + interval '3 minutes',
        max_experiment_minutes = coalesce(r.max_experiment_minutes, 60), primary_claims_required = true,
        checkpoint_enabled = true, checkpoint_attempt = least(3, r.checkpoint_attempt + 1),
        checkpoint_status = case when r.checkpoint_attempt > 0 then 'recovering' end,
        experiment_deadline_at = case
          when r.status = 'queued' and r.experiment_extension_minutes > 0
            then greatest(current_time_utc, r.experiment_deadline_at) + make_interval(mins => r.experiment_extension_minutes)
          else coalesce(r.experiment_deadline_at,
            current_time_utc + make_interval(mins => coalesce(r.max_experiment_minutes, 60)))
        end
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes,
      r.experiment_deadline_at, r.checkpoint_attempt, r.experiment_extension_minutes;
end
$$;

create or replace function public.research_observe_uploaded_run_history()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  current_row jsonb := to_jsonb(new);
  previous_row jsonb;
  stage text;
  status_at timestamptz;
begin
  if tg_op = 'UPDATE' then previous_row := to_jsonb(old); end if;
  if (previous_row->>'status') is distinct from new.status then
    status_at := case
      when new.status = 'awaiting_extension' then new.experiment_extension_requested_at
      when new.experiment_extension_minutes is not null and new.status in ('queued', 'running') then clock_timestamp()
      when new.status = 'queued' then new.requested_at
      when new.status = 'running' then new.started_at
      else new.finished_at
    end;
    insert into public.research_uploaded_worker_history (assessment_id, event)
      values (new.assessment_id, jsonb_build_object('status', new.status, 'at', coalesce(status_at, clock_timestamp())));
  elsif new.status = 'running' and new.lease_id is not null and new.lease_id is distinct from old.lease_id then
    insert into public.research_uploaded_worker_history (assessment_id, event)
      values (new.assessment_id, jsonb_build_object('status', 'worker_restarted', 'at', clock_timestamp()));
  end if;

  foreach stage in array array['provisioning', 'validating', 'saving'] loop
    if current_row->'milestones'->>stage is not null
        and current_row->'milestones'->>stage is distinct from previous_row->'milestones'->>stage then
      insert into public.research_uploaded_worker_history (assessment_id, event)
        values (new.assessment_id, jsonb_build_object('status', stage, 'at', current_row->'milestones'->>stage));
    end if;
  end loop;
  if current_row->>'checkpoint_status' = 'recovering'
      and previous_row->>'checkpoint_status' is distinct from 'recovering' then
    insert into public.research_uploaded_worker_history (assessment_id, event)
      values (new.assessment_id, jsonb_build_object('status', 'checkpoint_recovering', 'at', clock_timestamp()));
  end if;
  return null;
end
$$;

create or replace function public.research_claim_resumable_uploaded_assessment(p_lease uuid, p_guidance uuid)
returns table (
  assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer,
  experiment_deadline_at timestamptz, checkpoint_attempt integer
)
language sql security definer set search_path = '' as $$
  select c.assessment_id, c.owner_id, c.guidance_version_id, c.max_experiment_minutes,
    c.experiment_deadline_at, c.checkpoint_attempt
  from public.research_claim_resumable_uploaded_assessment(p_lease, p_guidance, false) c;
$$;

revoke all on function public.research_request_uploaded_assessment_extension(uuid,uuid),
  public.research_answer_uploaded_assessment_extension(uuid,uuid,timestamptz,integer),
  public.research_claim_resumable_uploaded_assessment(uuid,uuid,boolean)
  from public, anon, authenticated;
grant execute on function public.research_request_uploaded_assessment_extension(uuid,uuid),
  public.research_answer_uploaded_assessment_extension(uuid,uuid,timestamptz,integer),
  public.research_claim_resumable_uploaded_assessment(uuid,uuid,boolean) to service_role;

notify pgrst, 'reload schema';
commit;
