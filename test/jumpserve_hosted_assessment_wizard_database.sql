-- Run against an isolated database with the uploaded assessment wizard migration applied.
begin;

do $$
declare
  uploader uuid := gen_random_uuid();
  viewer uuid := gen_random_uuid();
  assessment uuid := gen_random_uuid();
  lease uuid := gen_random_uuid();
  later_lease uuid := gen_random_uuid();
  snapshot jsonb := '{"questions":{"paper":{"id":"paper","step":2,"prompt":"Which version?","why":"Match the source.","claim_ids":[],"experiment_ids":[]},"plan":{"id":"plan","step":3,"prompt":"Which trace?","why":"Check the observed paired result.","claim_ids":[],"experiment_ids":[]}}}';
  saved jsonb;
  refreshed jsonb;
begin
  insert into auth.users(id) values (uploader), (viewer);
  insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
    values (assessment, uploader, repeat('c', 64), 120);
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, status, lease_id, lease_expires_at)
    values (assessment, uploader, 'running', lease, clock_timestamp() + interval '2 minutes');

  if has_function_privilege('anon', 'public.research_sync_uploaded_assessment_wizard(uuid,uuid,jsonb)', 'execute')
      or has_function_privilege('authenticated', 'public.research_answer_uploaded_assessment_question(uuid,uuid,text,text)', 'execute')
      or public.research_sync_uploaded_assessment_wizard(assessment, later_lease, snapshot) is not null
      or public.research_answer_uploaded_assessment_question(uploader, assessment, 'paper', 'v2') is not null then
    raise exception 'Wizard access must require the active lease and a real question';
  end if;

  if public.research_sync_uploaded_assessment_wizard(assessment, lease, snapshot)->'questions' is distinct from snapshot->'questions'
      or public.research_answer_uploaded_assessment_question(viewer, assessment, 'paper', 'v3') is not null then
    raise exception 'Private questions were unavailable or accepted a non-owner reply';
  end if;
  saved := public.research_answer_uploaded_assessment_question(uploader, assessment, 'paper', 'v2');
  if saved->>'text' is distinct from 'v2'
      or public.research_answer_uploaded_assessment_question(uploader, assessment, 'paper', 'v2') is distinct from saved
      or public.research_answer_uploaded_assessment_question(uploader, assessment, 'paper', 'v3') is distinct from '{"conflict":true}'::jsonb
      or public.research_answer_uploaded_assessment_question(uploader, assessment, 'plan', null)->'text' is distinct from 'null'::jsonb then
    raise exception 'Wizard replies lost ownership, retry identity, or an explicit unavailable answer';
  end if;

  update public.research_uploaded_assessment_runs set lease_id = later_lease where assessment_id = assessment;
  refreshed := public.research_sync_uploaded_assessment_wizard(assessment, later_lease,
    '{"questions":{"paper":{"id":"paper","step":2,"prompt":"Different question"}}}');
  if refreshed->'answers'->'paper' is distinct from saved
      or refreshed->'questions' is distinct from snapshot->'questions'
      or public.research_sync_uploaded_assessment_wizard(assessment, lease, '{}') is not null then
    raise exception 'A replacement worker lost the original questions, replies, or lease fencing';
  end if;
end
$$;

rollback;
