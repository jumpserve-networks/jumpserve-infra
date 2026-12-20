-- Run in an isolated database with the uploaded worker summary migration applied.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  lease uuid := gen_random_uuid();
  replacement uuid := gen_random_uuid();
  started timestamptz := clock_timestamp() - interval '5 minutes';
  frozen timestamptz := started + interval '30 seconds';
  snapshot_at timestamptz := frozen + interval '10 seconds';
  resumed_at timestamptz := snapshot_at + interval '10 seconds';
  campaigns jsonb := '[{"experiment":1,"planned":3,"completed":1,"state":"running","trial":2}]';
  summary jsonb := jsonb_build_object('at', snapshot_at, 'task', 'generating', 'claims_identified', 3, 'claims_identified_at', started,
                                     'protocol_frozen_at', frozen, 'campaigns', campaigns);
  observed public.research_uploaded_assessment_runs;
  recorder text := 'public.research_record_uploaded_worker_summary(uuid,uuid,timestamptz,jsonb)';
begin
  insert into auth.users(id) values (uploader);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('a', 64), 23);
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, started_at, status, lease_id, lease_expires_at)
    values (assessment, uploader, started, 'running', lease, clock_timestamp() + interval '1 hour');

  if has_function_privilege('anon', recorder, 'execute') or has_function_privilege('authenticated', recorder, 'execute')
      or has_column_privilege('authenticated', 'public.research_uploaded_assessment_runs', 'worker_summary', 'select')
      or not has_function_privilege('service_role', recorder, 'execute') then
    raise exception 'The worker summary must require server access';
  end if;
  if public.research_record_uploaded_worker_summary(assessment, replacement, snapshot_at, summary)
      or public.research_record_uploaded_worker_summary(assessment, lease, clock_timestamp() + interval '1 minute', summary)
      or not public.research_record_uploaded_worker_summary(assessment, lease, snapshot_at, summary)
      or not public.research_record_uploaded_worker_summary(assessment, lease, snapshot_at, summary - 'campaigns')
      or not public.research_record_uploaded_worker_summary(assessment, lease, frozen,
        summary || jsonb_build_object('at', frozen, 'campaigns', '[]'::jsonb)) then
    raise exception 'Invalid access or idempotent write handling';
  end if;

  update public.research_uploaded_assessment_runs set lease_id = replacement where assessment_id = assessment;
  if public.research_record_uploaded_worker_summary(assessment, lease, snapshot_at, summary)
      or not public.research_record_uploaded_worker_summary(assessment, replacement, resumed_at,
        summary || jsonb_build_object('at', resumed_at, 'protocol_frozen_at', null, 'campaigns', '[]'::jsonb)) then
    raise exception 'The replacement lease did not fence the original lease';
  end if;
  select * into strict observed from public.research_uploaded_assessment_runs where assessment_id = assessment;
  if observed.worker_summary_lease_id is distinct from lease or observed.worker_summary->'campaigns' is distinct from campaigns then
    raise exception 'Inventory replay hid the previously recorded campaign summary';
  end if;

  if not public.research_record_uploaded_worker_summary(assessment, replacement, resumed_at,
    summary || jsonb_build_object('at', resumed_at, 'protocol_frozen_at', resumed_at)) then
    raise exception 'The replacement worker could not write a summary';
  end if;
  select * into strict observed from public.research_uploaded_assessment_runs where assessment_id = assessment;
  if observed.worker_summary_lease_id is distinct from replacement
      or (observed.worker_summary->>'protocol_frozen_at')::timestamptz is distinct from frozen then
    raise exception 'The original protocol milestone was lost on resume';
  end if;

  update public.research_uploaded_assessment_runs set lease_expires_at = clock_timestamp() - interval '1 second'
    where assessment_id = assessment;
  if public.research_record_uploaded_worker_summary(assessment, replacement, resumed_at,
    summary || jsonb_build_object('at', resumed_at)) then
    raise exception 'An expired lease accepted another summary';
  end if;
  update public.research_uploaded_assessment_runs set status = 'failed', lease_expires_at = clock_timestamp() + interval '1 minute'
    where assessment_id = assessment;
  if public.research_record_uploaded_worker_summary(assessment, replacement, resumed_at,
    summary || jsonb_build_object('at', resumed_at)) then
    raise exception 'A terminal run accepted another summary';
  end if;
end
$$;

rollback;
