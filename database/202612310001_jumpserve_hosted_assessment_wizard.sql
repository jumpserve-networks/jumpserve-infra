begin;

alter table public.research_uploaded_assessment_runs
  add column wizard_state jsonb check (wizard_state is null or jsonb_typeof(wizard_state) = 'object');

create function public.research_sync_uploaded_assessment_wizard(p_assessment uuid, p_lease uuid, p_snapshot jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  state jsonb;
  questions jsonb;
  previous jsonb;
begin
  if jsonb_typeof(p_snapshot) is distinct from 'object'
    or (p_snapshot ? 'questions' and jsonb_typeof(p_snapshot->'questions') is distinct from 'object')
    or (p_snapshot ? 'activity' and jsonb_typeof(p_snapshot->'activity') is distinct from 'object')
    or (p_snapshot - 'questions' - 'overview' - 'experiments' - 'activity') <> '{}'::jsonb then return null; end if;

  select coalesce(r.wizard_state, '{"answers":{}}'::jsonb) into state
    from public.research_uploaded_assessment_runs r where r.assessment_id = p_assessment
    and r.lease_id = p_lease and r.status = 'running' and r.lease_expires_at > clock_timestamp()
    for update;
  if not found then return null; end if;
  if p_snapshot = '{}'::jsonb then return state; end if;

  previous := state;
  questions := coalesce(p_snapshot->'questions', '{}'::jsonb) || coalesce(state->'questions', '{}'::jsonb);
  if (select count(*) from jsonb_object_keys(questions)) > 24 then return null; end if;
  state := (p_snapshot - 'questions' - 'activity') || state || jsonb_build_object('questions', questions);
  if p_snapshot ? 'activity' then
    state := jsonb_set(state, '{activity}', coalesce(state->'activity', '{}'::jsonb) || (p_snapshot->'activity'));
    if (select count(*) from jsonb_object_keys(state->'activity')) > 60 then return null; end if;
  end if;
  if length(state::text) > 380000 then return null; end if;
  if state is distinct from previous then
    update public.research_uploaded_assessment_runs set wizard_state = state
      where assessment_id = p_assessment;
  end if;
  return state;
end
$$;

create function public.research_answer_uploaded_assessment_question(
  p_owner uuid, p_assessment uuid, p_question text, p_text text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs%rowtype;
  previous jsonb;
  answer jsonb;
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
  if run.status not in ('queued', 'running', 'awaiting_extension') then return '{"conflict":true}'::jsonb; end if;

  answer := jsonb_build_object('text', p_text, 'answered_at', clock_timestamp());
  update public.research_uploaded_assessment_runs
    set wizard_state = jsonb_set(wizard_state, '{answers}', coalesce(wizard_state->'answers', '{}'::jsonb)
      || jsonb_build_object(p_question, answer))
    where assessment_id = p_assessment;
  return answer;
end
$$;

revoke all on function public.research_sync_uploaded_assessment_wizard(uuid,uuid,jsonb),
  public.research_answer_uploaded_assessment_question(uuid,uuid,text,text) from public, anon, authenticated;
grant execute on function public.research_sync_uploaded_assessment_wizard(uuid,uuid,jsonb),
  public.research_answer_uploaded_assessment_question(uuid,uuid,text,text) to service_role;

commit;
