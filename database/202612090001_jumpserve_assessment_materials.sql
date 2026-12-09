begin;

insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('research-assessment-materials', 'research-assessment-materials', false, 32000000, array['application/octet-stream']);

create policy research_assessment_materials_private on storage.objects as restrictive for all to anon, authenticated
  using (bucket_id <> 'research-assessment-materials') with check (bucket_id <> 'research-assessment-materials');

alter table public.research_uploaded_assessment_runs
  add column supporting_materials jsonb check (supporting_materials is null or (jsonb_typeof(supporting_materials) = 'object'
    and octet_length(supporting_materials::text) <= 510000 and visibility is not distinct from 'private'
    and supporting_materials - array['file', 'repository', 'clarification', 'archive', 'target'] = '{}'::jsonb)),
  add column resumed_from uuid,
  add constraint research_uploaded_materials_resume check ((resumed_from is not null)
    = coalesce(supporting_materials ? 'target', false));

create function public.research_queue_assessment_with_materials(
  p_owner uuid, p_assessment uuid, p_source uuid, p_materials jsonb
)
returns text language plpgsql security definer set search_path = '' as $$
declare
  source public.research_skill_sources;
  existing public.research_uploaded_assessment_runs;
  parent uuid := nullif(p_source, p_assessment);
begin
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
    values (p_assessment, p_owner, 'private', p_materials, parent) on conflict do nothing;
  if not found then return 'conflict'; end if;
  return 'queued';
end
$$;

create function public.research_claim_uploaded_assessment(p_lease uuid, p_guidance uuid, p_supports_materials boolean)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid)
language plpgsql security definer set search_path = '' as $$
begin
  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = now()
    where r.status = 'running' and r.lease_expires_at <= now();
  return query
    select r.assessment_id, r.owner_id, r.guidance_version_id from public.research_uploaded_assessment_runs r
    where r.lease_id = p_lease and r.status = 'running' and (p_supports_materials or r.supporting_materials is null);
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;
  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r where r.status = 'queued'
      and (p_supports_materials or r.supporting_materials is null)
      order by r.requested_at, r.assessment_id limit 1 for update skip locked
  )
  update public.research_uploaded_assessment_runs r
    set status = 'running', started_at = now(), lease_id = p_lease, lease_expires_at = now() + interval '2 hours',
        guidance_version_id = p_guidance
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id;
end
$$;

create or replace function public.research_claim_uploaded_assessment(p_lease uuid, p_guidance uuid)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid)
language sql security definer set search_path = '' as $$
  select * from public.research_claim_uploaded_assessment(p_lease, p_guidance, false)
$$;

revoke all on function public.research_queue_assessment_with_materials(uuid, uuid, uuid, jsonb),
  public.research_claim_uploaded_assessment(uuid, uuid, boolean) from public, anon, authenticated;
grant execute on function public.research_queue_assessment_with_materials(uuid, uuid, uuid, jsonb),
  public.research_claim_uploaded_assessment(uuid, uuid, boolean) to service_role;

notify pgrst, 'reload schema';
commit;
