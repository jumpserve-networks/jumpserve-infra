-- Run in an isolated database with the uploaded assessment migrations applied.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  ordinary uuid := gen_random_uuid();
  with_materials uuid := gen_random_uuid();
  legacy uuid := gen_random_uuid();
  lease uuid := gen_random_uuid();
  guidance uuid := gen_random_uuid();
  recorded public.research_uploaded_assessment_runs;
  claim record;
begin
  insert into auth.users(id) values (uploader);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count) values
    (ordinary, uploader, repeat('a', 64), 23), (with_materials, uploader, repeat('b', 64), 23),
    (legacy, uploader, repeat('c', 64), 23);
  if has_function_privilege('authenticated', 'public.research_queue_uploaded_assessment(uuid,uuid,text,integer)', 'execute')
      or has_function_privilege('anon', 'public.research_claim_uploaded_assessment_with_time_limit(uuid,uuid)', 'execute') then
    raise exception 'Only the server can queue or claim a timed job';
  end if;
  begin
    perform public.research_queue_uploaded_assessment(uploader, ordinary, 'public', 2881);
    raise exception 'An experiment limit over 48 hours was accepted';
  exception when invalid_parameter_value then null;
  end;
  if public.research_queue_uploaded_assessment(uploader, ordinary, 'public', 2880) <> 'queued'
      or public.research_queue_uploaded_assessment(uploader, ordinary, 'public', 2880) <> 'queued'
      or public.research_queue_uploaded_assessment(uploader, ordinary, 'public', 60) <> 'experiment_time_conflict' then
    raise exception 'A retry altered the uploaded assessment time limit';
  end if;
  if public.research_queue_assessment_with_materials(uploader, with_materials, with_materials,
      '{"clarification":"Use the saved baseline."}', 'public', 60) <> 'queued'
      or public.research_queue_assessment_with_materials(uploader, with_materials, with_materials,
      '{"clarification":"Use the saved baseline."}', 'public', 120) <> 'experiment_time_conflict' then
    raise exception 'Supporting materials did not retain the requested limit';
  end if;
  if exists (select 1 from public.research_claim_uploaded_assessment_with_claims(gen_random_uuid(), guidance)) then
    raise exception 'A legacy coordinator claimed a timed assessment';
  end if;
  update public.research_uploaded_assessment_runs set requested_at = clock_timestamp() - interval '1 day'
    where assessment_id = ordinary;
  select * into strict claim from public.research_claim_uploaded_assessment_with_time_limit(lease, guidance);
  select * into strict recorded from public.research_uploaded_assessment_runs where assessment_id = ordinary;
  if claim.assessment_id <> ordinary or claim.max_experiment_minutes <> 2880 or not recorded.primary_claims_required
      or recorded.lease_expires_at - recorded.started_at <> interval '49 hours' then
    raise exception 'The coordinator did not receive the limit and matching lease';
  end if;
  select * into strict claim from public.research_claim_uploaded_assessment_with_time_limit(lease, gen_random_uuid());
  if claim.assessment_id <> ordinary or claim.guidance_version_id <> guidance then
    raise exception 'A claim retry changed the leased job';
  end if;
  select * into strict claim from public.research_claim_uploaded_assessment_with_time_limit(gen_random_uuid(), guidance);
  if claim.assessment_id <> with_materials or claim.max_experiment_minutes <> 60 then
    raise exception 'The coordinator did not receive the materials run time limit';
  end if;
  if public.research_queue_uploaded_assessment(uploader, legacy, 'private') <> 'queued' then
    raise exception 'The legacy start operation no longer works';
  end if;
  select * into strict claim from public.research_claim_uploaded_assessment_with_time_limit(gen_random_uuid(), guidance);
  if claim.assessment_id <> legacy or claim.max_experiment_minutes <> 60 then
    raise exception 'A queued legacy upload did not get the one-hour default';
  end if;
end
$$;

rollback;
