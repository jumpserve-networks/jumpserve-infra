begin;

create table public.research_uploaded_worker_history (
  id bigint generated always as identity primary key,
  assessment_id uuid not null references public.research_uploaded_assessment_runs(assessment_id) on delete cascade,
  lease_id uuid,
  position bigint,
  event jsonb not null,
  unique (assessment_id, lease_id, position)
);

create index research_uploaded_worker_history_page
  on public.research_uploaded_worker_history (assessment_id, id);
alter table public.research_uploaded_worker_history enable row level security;
revoke all on public.research_uploaded_worker_history from public, anon, authenticated, service_role;
grant select on public.research_uploaded_worker_history to service_role;

create function public.research_append_uploaded_worker_history(
  p_assessment uuid, p_lease uuid, p_events jsonb
)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  expires_at timestamptz;
begin
  if jsonb_typeof(p_events) is distinct from 'array' or pg_column_size(p_events) > 32000 then
    return false;
  end if;
  if jsonb_array_length(p_events) not between 1 and 50 then
    return false;
  end if;
  select lease_expires_at into expires_at from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease and status = 'running'
      and lease_expires_at > clock_timestamp()
    for update;
  if not found or expires_at <= clock_timestamp() then return false; end if;

  insert into public.research_uploaded_worker_history (assessment_id, lease_id, position, event)
    select p_assessment, p_lease, item.position, item.event
      from jsonb_to_recordset(p_events) as item(position bigint, event jsonb)
      order by item.position
    on conflict (assessment_id, lease_id, position) do nothing;
  return true;
end
$$;

create function public.research_observe_uploaded_run_history()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  current_row jsonb := to_jsonb(new);
  previous_row jsonb;
  stage text;
  status_at timestamptz;
begin
  if tg_op = 'UPDATE' then previous_row := to_jsonb(old); end if;
  if (previous_row->>'status') is distinct from new.status then
    status_at := case new.status
      when 'queued' then new.requested_at
      when 'running' then new.started_at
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

create trigger research_observe_uploaded_run_history
  after insert or update on public.research_uploaded_assessment_runs
  for each row execute function public.research_observe_uploaded_run_history();

revoke all on function public.research_observe_uploaded_run_history() from public, anon, authenticated, service_role;
revoke all on function public.research_append_uploaded_worker_history(uuid,uuid,jsonb) from public, anon, authenticated;
grant execute on function public.research_append_uploaded_worker_history(uuid,uuid,jsonb) to service_role;

notify pgrst, 'reload schema';
commit;
