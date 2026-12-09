begin;

alter table public.research_uploaded_assessment_runs
  drop constraint research_uploaded_assessment_runs_check,
  add constraint research_uploaded_assessment_runs_supporting_materials_check
    check (supporting_materials is null or (jsonb_typeof(supporting_materials) = 'object'
      and octet_length(supporting_materials::text) <= 510000 and visibility is not null
      and supporting_materials - array['file', 'repository', 'clarification', 'archive', 'target'] = '{}'::jsonb));

create function public.research_queue_assessment_with_materials(
  p_owner uuid, p_assessment uuid, p_source uuid, p_materials jsonb, p_visibility text
)
returns text language plpgsql security definer set search_path = '' as $$
declare
  source public.research_skill_sources;
  existing public.research_uploaded_assessment_runs;
  parent uuid := nullif(p_source, p_assessment);
begin
  if p_visibility is null or p_visibility not in ('public', 'private') then
    raise exception 'Invalid assessment visibility' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('research-autonomy-v1', 0));
  select * into source from public.research_skill_sources where id = p_source and owner_id = p_owner for update;
  if not found then return null; end if;
  if p_materials is null or jsonb_typeof(p_materials) <> 'object' or p_materials = '{}'::jsonb
      or (parent is not null) is distinct from (p_materials ? 'target') then
    raise exception 'Invalid supporting materials' using errcode = '22023';
  end if;
  select * into existing from public.research_uploaded_assessment_runs where assessment_id = p_assessment;
  if found then
    if existing.owner_id <> p_owner then return null; end if;
    if existing.supporting_materials is distinct from p_materials or existing.resumed_from is distinct from parent then
      return 'conflict';
    end if;
    if existing.visibility is distinct from p_visibility then return 'visibility_conflict'; end if;
    return existing.status;
  end if;
  if exists (select 1 from public.research_skill_submissions where id = p_assessment) then return 'conflict'; end if;
  if parent is not null then
    if not exists (select 1 from public.research_skill_submissions
      where id = parent and owner_id = p_owner and completed_at is not null and study_id is null) then return null; end if;
    insert into public.research_skill_sources(id, owner_id, sha256, byte_count)
      values (p_assessment, p_owner, source.sha256, source.byte_count) on conflict do nothing;
    if not found then return 'conflict'; end if;
  end if;
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, visibility, supporting_materials, resumed_from)
    values (p_assessment, p_owner, p_visibility, p_materials, parent) on conflict do nothing;
  if not found then return 'conflict'; end if;
  return 'queued';
end
$$;

create or replace function public.research_queue_assessment_with_materials(
  p_owner uuid, p_assessment uuid, p_source uuid, p_materials jsonb
)
returns text language sql security definer set search_path = '' as $$
  select public.research_queue_assessment_with_materials(p_owner, p_assessment, p_source, p_materials, 'private')
$$;

revoke all on function public.research_queue_assessment_with_materials(uuid, uuid, uuid, jsonb, text)
  from public, anon, authenticated;
grant execute on function public.research_queue_assessment_with_materials(uuid, uuid, uuid, jsonb, text) to service_role;

notify pgrst, 'reload schema';
commit;
