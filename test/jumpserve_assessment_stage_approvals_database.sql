-- Run in an isolated database after the hosted wizard and stage approval migrations.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  viewer uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  legacy uuid := gen_random_uuid();
  guidance uuid := null;
  paper_worker uuid := gen_random_uuid();
  answer_worker uuid := gen_random_uuid();
  plan_worker uuid := gen_random_uuid();
  experiment_worker uuid := gen_random_uuid();
  ghost uuid := gen_random_uuid();
  questions jsonb := '{"questions":{"version":{"id":"version","step":2}}}';
begin
  insert into auth.users(id) values (uploader), (viewer);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('a', 64), 120), (legacy, uploader, repeat('b', 64), 120);
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id) values (assessment, uploader);
  if has_function_privilege('anon', 'public.research_continue_uploaded_wizard(uuid,uuid,smallint)', 'execute')
      or has_function_privilege('authenticated', 'public.research_finish_uploaded_wizard_step(uuid,uuid,smallint,boolean)', 'execute')
      or exists (select 1 from public.research_claim_resumable_uploaded_assessment(ghost, guidance, true))
      or public.research_continue_uploaded_wizard(uploader, assessment, 2::smallint) then
    raise exception 'An old coordinator or premature Continue could bypass staging';
  end if;
  if (select wizard_step from public.research_claim_resumable_uploaded_assessment(paper_worker, guidance, true, true)) is distinct from 2
      or public.research_finish_uploaded_wizard_step(assessment, ghost, 2::smallint, false) then
    raise exception 'The paper worker did not receive an exclusive lease';
  end if;
  update public.research_uploaded_assessment_runs set last_checkpoint_saved_at = clock_timestamp() where assessment_id = assessment;
  perform public.research_sync_uploaded_assessment_wizard(assessment, paper_worker, questions);
  if not public.research_finish_uploaded_wizard_step(assessment, paper_worker, 2::smallint, false)
      or exists (select 1 from public.research_claim_resumable_uploaded_assessment(ghost, guidance, true, true))
      or public.research_continue_uploaded_wizard(uploader, assessment, 2::smallint) then
    raise exception 'An unanswered question did not stop the assessment';
  end if;
  if public.research_answer_uploaded_assessment_question(viewer, assessment, 'version', 'v2') is not null
      or public.research_answer_uploaded_assessment_question(uploader, assessment, 'version', 'v2')->>'text' is distinct from 'v2' then
    raise exception 'Owner-only replies did not resume the question stage';
  end if;
  if (select wizard_step from public.research_claim_resumable_uploaded_assessment(answer_worker, guidance, true, true)) is distinct from 2
      or public.research_sync_uploaded_assessment_wizard(assessment, paper_worker, '{}') is not null then
    raise exception 'Reply should resume only the paper stage with a new lease';
  end if;
  insert into public.research_uploaded_assessment_claims(assessment_id,claim_id,page,claim,scope,criterion)
    values (assessment,'C1',1,'The delay changes.','One path.','Compare delay.');
  perform public.research_sync_uploaded_assessment_wizard(assessment, answer_worker, '{"overview":{"text":"A path comparison.","pages":[1]}}');
  if not public.research_finish_uploaded_wizard_step(assessment, answer_worker, 2::smallint, true)
      or exists (select 1 from public.research_claim_resumable_uploaded_assessment(ghost, guidance, true, true))
      or public.research_continue_uploaded_wizard(viewer, assessment, 2::smallint)
      or public.research_continue_uploaded_wizard(uploader, assessment, 3::smallint)
      or not public.research_continue_uploaded_wizard(uploader, assessment, 2::smallint)
      or not public.research_continue_uploaded_wizard(uploader, assessment, 2::smallint) then
    raise exception 'Stage approval did not pause and resume exactly once for the owner';
  end if;

  if (select wizard_step from public.research_claim_resumable_uploaded_assessment(plan_worker, guidance, true, true)) is distinct from 3 then
    raise exception 'The approved paper stage did not lead to a separate planning lease';
  end if;
  perform public.research_sync_uploaded_assessment_wizard(assessment, plan_worker, '{"experiments":[{"id":"E1"}]}');
  if not public.research_finish_uploaded_wizard_step(assessment, plan_worker, 3::smallint, true)
      or exists (select 1 from public.research_claim_resumable_uploaded_assessment(ghost, guidance, true, true))
      or not public.research_continue_uploaded_wizard(uploader, assessment, 3::smallint) then
    raise exception 'The experiment worker was not gated by the plan approval';
  end if;
  if (select c.wizard_step from public.research_claim_resumable_uploaded_assessment(experiment_worker, guidance, true, true) c
      where c.checkpoint_attempt = 1 and c.experiment_deadline_at > now() + interval '59 minutes') is distinct from 4 then
    raise exception 'Experiment execution did not start with its own lease and time limit';
  end if;
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, wizard_step) values (legacy, uploader, null);
  if (select c.assessment_id from public.research_claim_resumable_uploaded_assessment(ghost, guidance, true) c) is distinct from legacy then
    raise exception 'The legacy coordinator cannot finish earlier assessments';
  end if;
end
$$;

rollback;
