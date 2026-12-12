-- Run in an isolated database with the uploaded assessment telemetry migration applied.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  lease uuid := gen_random_uuid();
  started timestamptz := clock_timestamp() - interval '5 minutes';
  heartbeat timestamptz := started + interval '60 seconds';
  activity timestamptz := started + interval '45 seconds';
  observed public.research_uploaded_assessment_runs;
  recorder text := 'public.research_record_uploaded_assessment_telemetry(uuid,uuid,timestamptz,text,timestamptz)';
begin
  insert into auth.users(id) values (uploader);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('a', 64), 23);
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, started_at, status, lease_id, lease_expires_at)
    values (assessment, uploader, started, 'running', lease, clock_timestamp() + interval '1 hour');

  if has_function_privilege('anon', recorder, 'execute') or has_function_privilege('authenticated', recorder, 'execute')
      or not has_function_privilege('service_role', recorder, 'execute') then
    raise exception 'Telemetry writes must require the server role';
  end if;
  if public.research_record_uploaded_assessment_telemetry(assessment, gen_random_uuid(), heartbeat, null, null)
      or public.research_record_uploaded_assessment_telemetry(assessment, lease, null, 'raw log', activity)
      or public.research_record_uploaded_assessment_telemetry(assessment, lease, clock_timestamp() + interval '1 minute', null, null) then
    raise exception 'Stored telemetry from the wrong lease, a raw activity string, or a future timestamp';
  end if;

  if not public.research_record_uploaded_assessment_telemetry(assessment, lease, heartbeat, null, null)
      or not public.research_record_uploaded_assessment_telemetry(assessment, lease, null, 'command_completed', activity)
      or not public.research_record_uploaded_assessment_telemetry(assessment, lease, heartbeat, 'command_completed', activity)
      or not public.research_record_uploaded_assessment_telemetry(assessment, lease, heartbeat - interval '30 seconds', 'command_started', activity - interval '10 seconds') then
    raise exception 'Active lease telemetry failed independent, repeated, or out-of-order delivery';
  end if;
  select * into strict observed from public.research_uploaded_assessment_runs where assessment_id = assessment;
  if observed.worker_heartbeat_at is distinct from heartbeat or observed.worker_activity_at is distinct from activity
      or observed.worker_activity_kind is distinct from 'command_completed' then
    raise exception 'An older signal overwrote a newer heartbeat or activity';
  end if;

  update public.research_uploaded_assessment_runs set lease_expires_at = clock_timestamp() - interval '1 second'
    where assessment_id = assessment;
  if public.research_record_uploaded_assessment_telemetry(assessment, lease, heartbeat, null, null) then
    raise exception 'An expired lease could write telemetry';
  end if;
  update public.research_uploaded_assessment_runs set status = 'failed', lease_expires_at = clock_timestamp() + interval '1 minute'
    where assessment_id = assessment;
  if public.research_record_uploaded_assessment_telemetry(assessment, lease, heartbeat, null, null) then
    raise exception 'A finished run could write telemetry';
  end if;
end
$$;

rollback;
