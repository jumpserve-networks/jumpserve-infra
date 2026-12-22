-- Run in an isolated database with the uploaded worker history migration applied.
begin;

alter table public.research_uploaded_assessment_runs
  add column if not exists milestones jsonb,
  add column if not exists checkpoint_status text;

do $$
declare
  uploader uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  lease uuid := gen_random_uuid();
  replacement uuid := gen_random_uuid();
  observed timestamptz := clock_timestamp() - interval '1 minute';
  events jsonb := jsonb_build_array(
    jsonb_build_object('position', 1, 'event', jsonb_build_object('status', 'command_started', 'at', observed)),
    jsonb_build_object('position', 2, 'event', jsonb_build_object('status', 'command_completed', 'at', observed))
  );
  recorder text := 'public.research_append_uploaded_worker_history(uuid,uuid,jsonb)';
begin
  insert into auth.users(id) values (uploader);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('a', 64), 200);
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id) values (assessment, uploader);
  update public.research_uploaded_assessment_runs
    set status = 'running', started_at = observed, lease_id = lease, lease_expires_at = clock_timestamp() + interval '1 hour'
    where assessment_id = assessment;

  if has_table_privilege('anon', 'public.research_uploaded_worker_history', 'SELECT')
      or has_table_privilege('authenticated', 'public.research_uploaded_worker_history', 'SELECT')
      or has_function_privilege('authenticated', recorder, 'EXECUTE')
      or not has_function_privilege('service_role', recorder, 'EXECUTE') then
    raise exception 'Worker history must require server access';
  end if;
  if public.research_append_uploaded_worker_history(assessment, replacement, events)
      or not public.research_append_uploaded_worker_history(assessment, lease, events)
      or not public.research_append_uploaded_worker_history(assessment, lease, events) then
    raise exception 'Worker history did not enforce lease ownership or accept a retry';
  end if;
  update public.research_uploaded_assessment_runs
    set lease_id = replacement, checkpoint_status = 'recovering' where assessment_id = assessment;
  if public.research_append_uploaded_worker_history(assessment, lease, events)
      or not public.research_append_uploaded_worker_history(assessment, replacement, events) then
    raise exception 'Worker history did not fence the superseded lease';
  end if;
  update public.research_uploaded_assessment_runs set milestones = jsonb_build_object('saving', clock_timestamp())
    where assessment_id = assessment;
  update public.research_uploaded_assessment_runs set status = 'completed', finished_at = clock_timestamp()
    where assessment_id = assessment;
  if public.research_append_uploaded_worker_history(assessment, replacement, events) then
    raise exception 'A terminal run accepted worker history';
  end if;
  if (select array_agg(event->>'status' order by id) from public.research_uploaded_worker_history
        where assessment_id = assessment)
      is distinct from array['queued', 'running', 'command_started', 'command_completed', 'worker_restarted',
        'checkpoint_recovering', 'command_started', 'command_completed', 'saving', 'completed'] then
    raise exception 'Worker history lost, duplicated, or reordered transitions';
  end if;
  if (select count(*) from public.research_uploaded_worker_history
        where assessment_id = assessment and lease_id = lease and (event->>'at')::timestamptz = observed) <> 2 then
    raise exception 'Worker history lost original event timestamps';
  end if;
  delete from public.research_uploaded_assessment_runs where assessment_id = assessment;
  if exists (select 1 from public.research_uploaded_worker_history where assessment_id = assessment) then
    raise exception 'Deleted runs retained worker history';
  end if;
end
$$;

rollback;
