begin;

-- Only newly queued assessments use the staged workflow. Existing runs can finish on their current leases.
alter table public.research_uploaded_assessment_runs
  add column wizard_step smallint check (wizard_step between 2 and 4),
  drop constraint research_uploaded_assessment_runs_status_check,
  add constraint research_uploaded_assessment_runs_status_check check (
    status in ('queued', 'running', 'awaiting_inputs', 'awaiting_continue', 'awaiting_extension', 'completed', 'failed')
    and (status not in ('awaiting_inputs', 'awaiting_continue') or coalesce(wizard_step in (2, 3), false))
  );

alter table public.research_uploaded_assessment_runs
  alter column wizard_step set default 2,
  alter column checkpoint_enabled set default true;

create function public.research_claim_resumable_uploaded_assessment(
  p_lease uuid, p_guidance uuid, p_supports_extensions boolean, p_supports_stages boolean
)
returns table (
  assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer,
  experiment_deadline_at timestamptz, checkpoint_attempt integer, experiment_extension_minutes integer, wizard_step smallint
)
language plpgsql security definer set search_path = '' as $$
declare
  current_time_utc timestamptz := clock_timestamp();
begin
  return query select r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes,
    r.experiment_deadline_at, r.checkpoint_attempt, r.experiment_extension_minutes, r.wizard_step
    from public.research_uploaded_assessment_runs r
    where r.lease_id = p_lease and r.status = 'running' and r.checkpoint_enabled and r.lease_expires_at > current_time_utc
      and (p_supports_extensions or r.experiment_extension_requested_at is null)
      and (p_supports_stages or r.wizard_step is null);
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;

  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = current_time_utc
    where r.status = 'running' and r.lease_expires_at <= current_time_utc
      and (p_supports_extensions or r.experiment_extension_requested_at is null)
      and (p_supports_stages or r.wizard_step is null)
      and ((r.checkpoint_enabled and r.checkpoint_attempt >= 3) or not r.checkpoint_enabled);

  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r
      where (p_supports_extensions or r.experiment_extension_requested_at is null)
        and (p_supports_stages or r.wizard_step is null)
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
          else coalesce(r.experiment_deadline_at, current_time_utc + make_interval(mins => case r.wizard_step
            when 2 then 8 when 3 then 15 else coalesce(r.max_experiment_minutes, 60) end))
        end
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes,
      r.experiment_deadline_at, r.checkpoint_attempt, r.experiment_extension_minutes, r.wizard_step;
end
$$;

create or replace function public.research_claim_resumable_uploaded_assessment(
  p_lease uuid, p_guidance uuid, p_supports_extensions boolean
)
returns table (
  assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer,
  experiment_deadline_at timestamptz, checkpoint_attempt integer, experiment_extension_minutes integer
)
language sql security definer set search_path = '' as $$
  select c.assessment_id, c.owner_id, c.guidance_version_id, c.max_experiment_minutes,
    c.experiment_deadline_at, c.checkpoint_attempt, c.experiment_extension_minutes
  from public.research_claim_resumable_uploaded_assessment(p_lease, p_guidance, p_supports_extensions, false) c;
$$;

create function public.research_uploaded_wizard_has_questions(p_state jsonb, p_step smallint)
returns boolean language sql immutable set search_path = '' as $$
  select exists (
    select 1 from jsonb_each(coalesce(p_state->'questions', '{}'::jsonb)) q
    where q.value->>'step' = p_step::text and not (coalesce(p_state->'answers', '{}'::jsonb) ? q.key)
  );
$$;

-- Called only after the coordinator has verified a durable stage result and worker teardown.
create function public.research_finish_uploaded_wizard_step(
  p_assessment uuid, p_lease uuid, p_step smallint, p_ready boolean
)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs%rowtype;
  waiting boolean;
begin
  if p_step is null or p_step not in (2, 3) or p_ready is null then return false; end if;
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease and wizard_step = p_step for update;
  if not found then return false; end if;
  if run.status in ('awaiting_inputs', 'awaiting_continue') then return true; end if;
  if run.status <> 'running' or run.lease_expires_at is null or run.lease_expires_at <= clock_timestamp()
      or run.last_checkpoint_saved_at is null then return false; end if;

  waiting := public.research_uploaded_wizard_has_questions(run.wizard_state, p_step);
  if p_ready and (waiting or
      (p_step = 2 and (run.wizard_state->'overview' is null or not exists (
        select 1 from public.research_uploaded_assessment_claims c where c.assessment_id = p_assessment
      ))) or
      (p_step = 3 and run.wizard_state->'experiments'->0 is null)) then return false; end if;

  update public.research_uploaded_assessment_runs
    set status = case when p_ready then 'awaiting_continue' when waiting then 'awaiting_inputs' else 'queued' end,
        requested_at = case when not p_ready and not waiting then clock_timestamp() else requested_at end,
        started_at = case when not p_ready and not waiting then null else started_at end,
        lease_expires_at = null, experiment_deadline_at = null, checkpoint_attempt = 0
    where assessment_id = p_assessment;
  return true;
end
$$;

create function public.research_continue_uploaded_wizard(p_owner uuid, p_assessment uuid, p_step smallint)
returns boolean language plpgsql security definer set search_path = '' as $$
declare run public.research_uploaded_assessment_runs%rowtype;
begin
  if p_step is null or p_step not in (2, 3) then return false; end if;
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and owner_id = p_owner for update;
  if not found or run.wizard_step is null then return false; end if;
  if run.wizard_step > p_step then return true; end if;
  if run.wizard_step <> p_step or run.status <> 'awaiting_continue'
    or public.research_uploaded_wizard_has_questions(run.wizard_state, p_step) then return false; end if;
  update public.research_uploaded_assessment_runs
    set wizard_step = p_step + 1, status = 'queued', requested_at = clock_timestamp(), started_at = null,
        lease_id = null, lease_expires_at = null, experiment_deadline_at = null, checkpoint_attempt = 0,
        worker_heartbeat_at = null, worker_activity_kind = null, worker_activity_at = null, milestones = '{}'
    where assessment_id = p_assessment;
  return true;
end
$$;

create or replace function public.research_answer_uploaded_assessment_question(
  p_owner uuid, p_assessment uuid, p_question text, p_text text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs%rowtype;
  previous jsonb;
  answer jsonb;
  next_state jsonb;
  resume_step boolean;
begin
  if p_question is null or p_question !~ '^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$'
    or (p_text is not null and length(btrim(p_text)) not between 1 and 2000) then return null; end if;
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and owner_id = p_owner for update;
  if not found or run.wizard_state->'questions'->p_question is null then return null; end if;

  previous := run.wizard_state->'answers'->p_question;
  if previous is not null then
    if previous->>'text' is not distinct from p_text then return previous; end if;
    return '{"conflict":true}'::jsonb;
  end if;
  if run.status not in ('queued', 'running', 'awaiting_inputs', 'awaiting_extension') then return '{"conflict":true}'::jsonb; end if;
  answer := jsonb_build_object('text', p_text, 'answered_at', clock_timestamp());
  next_state := jsonb_set(run.wizard_state, '{answers}', coalesce(run.wizard_state->'answers', '{}'::jsonb)
      || jsonb_build_object(p_question, answer));
  resume_step := run.status = 'awaiting_inputs'
    and not public.research_uploaded_wizard_has_questions(next_state, run.wizard_step);
  update public.research_uploaded_assessment_runs
    set wizard_state = next_state,
        status = case when resume_step then 'queued' else status end,
        requested_at = case when resume_step then clock_timestamp() else requested_at end,
        started_at = case when resume_step then null else started_at end,
        lease_id = case when resume_step then null else lease_id end
    where assessment_id = p_assessment;
  return answer;
end
$$;

revoke all on function public.research_claim_resumable_uploaded_assessment(uuid,uuid,boolean,boolean),
  public.research_uploaded_wizard_has_questions(jsonb,smallint),
  public.research_finish_uploaded_wizard_step(uuid,uuid,smallint,boolean),
  public.research_continue_uploaded_wizard(uuid,uuid,smallint) from public, anon, authenticated;
grant execute on function public.research_claim_resumable_uploaded_assessment(uuid,uuid,boolean,boolean),
  public.research_finish_uploaded_wizard_step(uuid,uuid,smallint,boolean),
  public.research_continue_uploaded_wizard(uuid,uuid,smallint) to service_role;

notify pgrst, 'reload schema';
commit;
