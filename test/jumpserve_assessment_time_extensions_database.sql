-- Run in an isolated database with the uploaded assessment migrations applied.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  other_user uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  guidance uuid := gen_random_uuid();
  original_lease uuid := gen_random_uuid();
  extended_lease uuid := gen_random_uuid();
  final_lease uuid := gen_random_uuid();
  checkpoint_at timestamptz := clock_timestamp();
  requested timestamptz;
  extended_deadline timestamptz;
  claim record;
begin
  insert into auth.users(id) values (uploader), (other_user);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('a', 64), 23);
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, max_experiment_minutes)
    values (assessment, uploader, 60);
  select * into strict claim from public.research_claim_resumable_uploaded_assessment(original_lease, guidance, true);

  if has_function_privilege('authenticated',
        'public.research_answer_uploaded_assessment_extension(uuid,uuid,timestamptz,integer)', 'execute')
      or has_function_privilege('anon', 'public.research_request_uploaded_assessment_extension(uuid,uuid)', 'execute')
      or public.research_request_uploaded_assessment_extension(assessment, original_lease)
      or not public.research_update_uploaded_checkpoint(assessment, original_lease, checkpoint_at, 'saved', false) then
    raise exception 'Extension access or checkpoint requirement is not enforced';
  end if;
  update public.research_uploaded_assessment_runs set experiment_deadline_at = clock_timestamp() - interval '1 second'
    where assessment_id = assessment;
  if public.research_request_uploaded_assessment_extension(assessment, extended_lease)
      or not public.research_request_uploaded_assessment_extension(assessment, original_lease)
      or not public.research_request_uploaded_assessment_extension(assessment, original_lease)
      or exists (select 1 from public.research_claim_resumable_uploaded_assessment(extended_lease, guidance, true)) then
    raise exception 'The pending decision did not fence other leases or preserve the request on retry';
  end if;
  select experiment_extension_requested_at into strict requested from public.research_uploaded_assessment_runs
    where assessment_id = assessment and status = 'awaiting_extension';

  if public.research_answer_uploaded_assessment_extension(other_user, assessment, requested, 30) is not null
      or public.research_answer_uploaded_assessment_extension(uploader, assessment, requested - interval '1 second', 30)
        is distinct from 'unavailable'
      or public.research_answer_uploaded_assessment_extension(uploader, assessment, requested, 2880)
        is distinct from 'invalid_time'
      or public.research_answer_uploaded_assessment_extension(uploader, assessment, requested, 30)
        is distinct from 'accepted'
      or public.research_answer_uploaded_assessment_extension(uploader, assessment, requested, 30)
        is distinct from 'accepted'
      or public.research_answer_uploaded_assessment_extension(uploader, assessment, requested, 25)
        is distinct from 'unavailable'
      or exists (select 1 from public.research_claim_resumable_uploaded_assessment(extended_lease, guidance)) then
    raise exception 'The approval did not enforce ownership, budget, request identity, or idempotence';
  end if;
  select * into strict claim from public.research_claim_resumable_uploaded_assessment(extended_lease, gen_random_uuid(), true);
  extended_deadline := claim.experiment_deadline_at;
  if claim.assessment_id <> assessment or claim.guidance_version_id <> guidance or claim.checkpoint_attempt <> 2
      or claim.max_experiment_minutes <> 90 or claim.experiment_extension_minutes <> 30
      or extended_deadline not between clock_timestamp() + interval '29 minutes' and clock_timestamp() + interval '30 minutes'
      or (select last_checkpoint_saved_at from public.research_uploaded_assessment_runs where assessment_id = assessment)
        is distinct from checkpoint_at then
    raise exception 'Approved work lost its assessment, evidence, or additional time';
  end if;

  if not public.research_request_uploaded_assessment_extension(assessment, extended_lease) then
    raise exception 'The second time extension request was not saved';
  end if;
  select experiment_extension_requested_at into strict requested from public.research_uploaded_assessment_runs
    where assessment_id = assessment and status = 'awaiting_extension';
  if public.research_answer_uploaded_assessment_extension(uploader, assessment, requested, 0) is distinct from 'accepted' then
    raise exception 'The owner could not decline';
  end if;
  select * into strict claim from public.research_claim_resumable_uploaded_assessment(final_lease, guidance, true);
  if claim.max_experiment_minutes <> 90 or claim.experiment_extension_minutes <> 0
      or claim.experiment_deadline_at is distinct from extended_deadline
      or public.research_request_uploaded_assessment_extension(assessment, final_lease) then
    raise exception 'Finalization after declining granted extra time or accepted another extension request';
  end if;
  if (select count(*) from public.research_uploaded_worker_history where assessment_id = assessment
        and event->>'status' = 'awaiting_extension') <> 2 then
    raise exception 'The extension requests were not recorded in the worker history';
  end if;
end
$$;

rollback;
