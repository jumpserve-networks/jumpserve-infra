-- Run in an isolated database with the uploaded assessment migrations applied.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  guidance uuid := gen_random_uuid();
  first_lease uuid := gen_random_uuid();
  second_lease uuid := gen_random_uuid();
  third_lease uuid := gen_random_uuid();
  first_claim record;
  resumed record;
  recorded public.research_uploaded_assessment_runs;
  checkpoint_time timestamptz := clock_timestamp();
begin
  insert into auth.users(id) values (uploader);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('a',64), 23);
  if has_function_privilege('authenticated', 'public.research_update_uploaded_checkpoint(uuid,uuid,timestamptz,text,boolean)', 'execute')
      or has_function_privilege('anon', 'public.research_claim_resumable_uploaded_assessment(uuid,uuid)', 'execute') then
    raise exception 'A browser role has checkpoint write access';
  end if;
  if public.research_queue_uploaded_assessment(uploader, assessment, 'private', 2880) <> 'queued' then
    raise exception 'Could not queue the fixture';
  end if;
  select * into strict first_claim from public.research_claim_resumable_uploaded_assessment(first_lease, guidance);
  if first_claim.assessment_id <> assessment or first_claim.checkpoint_attempt <> 1
      or first_claim.max_experiment_minutes <> 2880 or first_claim.experiment_deadline_at <= clock_timestamp() then
    raise exception 'The first lease did not pin the experiment deadline';
  end if;
  if not public.research_update_uploaded_checkpoint(assessment, first_lease, checkpoint_time, 'saved', false) then
    raise exception 'The live lease could not save a checkpoint';
  end if;
  if not public.research_update_uploaded_checkpoint(assessment, first_lease, null, 'paused', true) then
    raise exception 'The live lease could not schedule a retry';
  end if;
  if exists (select 1 from public.research_claim_resumable_uploaded_assessment(second_lease, gen_random_uuid())) then
    raise exception 'A second coordinator got a live lease';
  end if;
  update public.research_uploaded_assessment_runs set lease_expires_at = clock_timestamp() - interval '1 second'
    where assessment_id = assessment;
  if exists (select 1 from public.research_claim_uploaded_assessment_with_time_limit(second_lease, gen_random_uuid())) then
    raise exception 'A legacy coordinator took a resumable assessment';
  end if;
  select * into strict resumed from public.research_claim_resumable_uploaded_assessment(second_lease, gen_random_uuid());
  if resumed.assessment_id <> assessment or resumed.checkpoint_attempt <> 2
      or resumed.guidance_version_id <> guidance or resumed.experiment_deadline_at <> first_claim.experiment_deadline_at then
    raise exception 'Reclaim changed the assessment, pinned guidance, or original budget';
  end if;
  if public.research_update_uploaded_checkpoint(assessment, first_lease, checkpoint_time, 'saved', false)
      or not public.research_update_uploaded_checkpoint(assessment, second_lease, checkpoint_time - interval '1 minute', 'saved', false) then
    raise exception 'The checkpoint write did not enforce the active lease';
  end if;
  select * into strict recorded from public.research_uploaded_assessment_runs where assessment_id = assessment;
  if recorded.last_checkpoint_saved_at <> checkpoint_time or recorded.status <> 'running' then
    raise exception 'An overlapping checkpoint moved the timestamp backwards';
  end if;
  update public.research_uploaded_assessment_runs set lease_expires_at = clock_timestamp() - interval '1 second'
    where assessment_id = assessment;
  select * into strict resumed from public.research_claim_resumable_uploaded_assessment(third_lease, gen_random_uuid());
  if resumed.checkpoint_attempt <> 3 then raise exception 'Expected one final attempt'; end if;
  update public.research_uploaded_assessment_runs set lease_expires_at = clock_timestamp() - interval '1 second'
    where assessment_id = assessment;
  if exists (select 1 from public.research_claim_resumable_uploaded_assessment(gen_random_uuid(), gen_random_uuid())) then
    raise exception 'Exceeded the attempt limit';
  end if;
  select * into strict recorded from public.research_uploaded_assessment_runs where assessment_id = assessment;
  if recorded.status <> 'failed' or recorded.last_checkpoint_saved_at <> checkpoint_time then
    raise exception 'The expired assessment lost its checkpoint metadata';
  end if;
end
$$;

rollback;
