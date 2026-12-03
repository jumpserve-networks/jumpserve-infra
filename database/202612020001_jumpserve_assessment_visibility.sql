begin;

alter table public.research_uploaded_assessment_runs
  add column visibility text check (visibility in ('public', 'private')),
  alter column visibility set default 'private';

alter table public.research_skill_submissions
  add column visibility text check (visibility in ('public', 'private'));

-- Existing submissions and in-flight runs retain their previous access.
-- A new manual save remains private until its owner explicitly shares it.
alter table public.research_skill_submissions alter column visibility set default 'private';

create index research_skill_public_catalog
  on public.research_skill_submissions(completed_at desc, id desc)
  where visibility = 'public' and study_id is null and completed_at is not null;

create function public.research_queue_uploaded_assessment(
  p_owner uuid, p_assessment uuid, p_visibility text
)
returns text language plpgsql security definer set search_path = '' as $$
declare
  queued_status text;
  queued_visibility text;
begin
  if p_visibility is null or p_visibility not in ('public', 'private') then
    raise exception 'Invalid assessment visibility' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.research_skill_sources where id = p_assessment and owner_id = p_owner
  ) then
    return null;
  end if;
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, visibility)
    select p_assessment, p_owner, p_visibility
    where not exists (
      select 1 from public.research_skill_submissions
      where id = p_assessment and owner_id = p_owner
        and (completed_at is not null or study_id is not null)
    )
    on conflict do nothing;
  select status, visibility into queued_status, queued_visibility
    from public.research_uploaded_assessment_runs where assessment_id = p_assessment and owner_id = p_owner;
  if found then
    if coalesce(queued_visibility, 'private') <> p_visibility then return 'visibility_conflict'; end if;
    return queued_status;
  end if;
  return 'completed';
end
$$;

revoke all on function public.research_queue_uploaded_assessment(uuid,uuid,text)
  from public, anon, authenticated;
grant execute on function public.research_queue_uploaded_assessment(uuid,uuid,text) to service_role;

create or replace function public.research_finish_uploaded_assessment(
  p_assessment uuid, p_lease uuid, p_hash text, p_bundle jsonb
)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs;
  result_id uuid;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('research-autonomy-v1', 0));
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease for update;
  if not found then return null; end if;
  if run.status = 'completed' then
    select id into result_id from public.research_skill_generator_results
      where id = run.generator_result_id and bundle_sha256 = p_hash;
    return result_id;
  end if;
  if run.status <> 'running' or run.lease_expires_at <= now()
      or p_bundle #>> '{skill_instructions,source}' is distinct from 'supabase'
      or p_bundle #>> '{skill_instructions,version_id}' is distinct from run.guidance_version_id::text then
    return null;
  end if;
  perform public.research_skill_save_from_source(run.owner_id, p_hash, p_bundle, p_assessment);
  result_id := public.research_skill_save_generator_result(run.owner_id, p_assessment, p_hash, p_bundle);
  update public.research_skill_submissions set visibility = run.visibility
    where id = p_assessment and owner_id = run.owner_id and study_id is null;
  update public.research_uploaded_assessment_runs set status = 'completed', finished_at = now(),
    generator_result_id = result_id where assessment_id = p_assessment;
  return result_id;
end
$$;

create or replace function public.research_skill_shared(p_study uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select s.bundle from public.research_skill_submissions s
      join public.research_studies a on a.id = s.study_id
      where s.study_id = p_study and a.deleted_at is null),
    (select s.bundle #- '{paper,pdf_copy}' from public.research_skill_submissions s
      where s.id = p_study and s.study_id is null and s.completed_at is not null and s.visibility = 'public')
  )
$$;

notify pgrst, 'reload schema';
commit;
