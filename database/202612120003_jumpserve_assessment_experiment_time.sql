begin;

alter table public.research_uploaded_assessment_runs
  add column max_experiment_minutes integer check (max_experiment_minutes between 1 and 2880);

create function public.research_queue_uploaded_assessment(
  p_owner uuid, p_assessment uuid, p_visibility text, p_max_experiment_minutes integer
)
returns text language plpgsql security definer set search_path = '' as $$
declare existing public.research_uploaded_assessment_runs;
begin
  if p_visibility is null or p_visibility not in ('public', 'private') then
    raise exception 'Invalid assessment visibility' using errcode = '22023';
  end if;
  if p_max_experiment_minutes is null or p_max_experiment_minutes not between 1 and 2880 then
    raise exception 'Invalid maximum experiment time' using errcode = '22023';
  end if;
  if not exists (select 1 from public.research_skill_sources where id = p_assessment and owner_id = p_owner) then
    return null;
  end if;
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, visibility, max_experiment_minutes)
    select p_assessment, p_owner, p_visibility, p_max_experiment_minutes
    where not exists (
      select 1 from public.research_skill_submissions where id = p_assessment and owner_id = p_owner
        and (completed_at is not null or study_id is not null)
    ) on conflict do nothing;
  select * into existing from public.research_uploaded_assessment_runs where assessment_id = p_assessment and owner_id = p_owner;
  if not found then return 'completed'; end if;
  if coalesce(existing.visibility, 'private') <> p_visibility then return 'visibility_conflict'; end if;
  if coalesce(existing.max_experiment_minutes, 60) <> p_max_experiment_minutes then return 'experiment_time_conflict'; end if;
  return existing.status;
end
$$;

create function public.research_queue_assessment_with_materials(
  p_owner uuid, p_assessment uuid, p_source uuid, p_materials jsonb, p_visibility text, p_max_experiment_minutes integer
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
  if p_max_experiment_minutes is null or p_max_experiment_minutes not between 1 and 2880 then
    raise exception 'Invalid maximum experiment time' using errcode = '22023';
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
    if coalesce(existing.max_experiment_minutes, 60) <> p_max_experiment_minutes then return 'experiment_time_conflict'; end if;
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
  insert into public.research_uploaded_assessment_runs(assessment_id, owner_id, visibility, supporting_materials, resumed_from, max_experiment_minutes)
    values (p_assessment, p_owner, p_visibility, p_materials, parent, p_max_experiment_minutes) on conflict do nothing;
  if not found then return 'conflict'; end if;
  return 'queued';
end
$$;

create function public.research_claim_uploaded_assessment(
  p_lease uuid, p_guidance uuid, p_supports_materials boolean, p_supports_experiment_time boolean
)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer)
language plpgsql security definer set search_path = '' as $$
begin
  update public.research_uploaded_assessment_runs r set status = 'failed', finished_at = now()
    where r.status = 'running' and r.lease_expires_at <= now();
  return query
    select r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes
    from public.research_uploaded_assessment_runs r where r.lease_id = p_lease and r.status = 'running'
      and (p_supports_materials or r.supporting_materials is null)
      and (p_supports_experiment_time or r.max_experiment_minutes is null);
  if found then return; end if;
  if exists (select 1 from public.research_uploaded_assessment_runs r where r.lease_id = p_lease) then return; end if;
  return query with next_run as (
    select r.assessment_id from public.research_uploaded_assessment_runs r where r.status = 'queued'
      and (p_supports_materials or r.supporting_materials is null)
      and (p_supports_experiment_time or r.max_experiment_minutes is null)
      order by r.requested_at, r.assessment_id limit 1 for update skip locked
  )
  update public.research_uploaded_assessment_runs r
    set status = 'running', started_at = now(), guidance_version_id = p_guidance, lease_id = p_lease,
        lease_expires_at = now() + make_interval(mins => coalesce(r.max_experiment_minutes, 60) + 60),
        max_experiment_minutes = case when p_supports_experiment_time then coalesce(r.max_experiment_minutes, 60) end,
        primary_claims_required = r.primary_claims_required or p_supports_experiment_time
    from next_run where r.assessment_id = next_run.assessment_id
    returning r.assessment_id, r.owner_id, r.guidance_version_id, r.max_experiment_minutes;
end
$$;

create or replace function public.research_claim_uploaded_assessment(p_lease uuid, p_guidance uuid, p_supports_materials boolean)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid)
language sql security definer set search_path = '' as $$
  select c.assessment_id, c.owner_id, c.guidance_version_id
  from public.research_claim_uploaded_assessment(p_lease, p_guidance, p_supports_materials, false) c
$$;

create function public.research_claim_uploaded_assessment_with_time_limit(p_lease uuid, p_guidance uuid)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid, max_experiment_minutes integer)
language sql security definer set search_path = '' as $$
  select * from public.research_claim_uploaded_assessment(p_lease, p_guidance, true, true)
$$;

revoke all on function public.research_claim_uploaded_assessment(uuid,uuid,boolean,boolean)
  from public, anon, authenticated, service_role;
revoke all on function public.research_queue_uploaded_assessment(uuid,uuid,text,integer),
  public.research_queue_assessment_with_materials(uuid,uuid,uuid,jsonb,text,integer),
  public.research_claim_uploaded_assessment_with_time_limit(uuid,uuid) from public, anon, authenticated;
grant execute on function public.research_queue_uploaded_assessment(uuid,uuid,text,integer),
  public.research_queue_assessment_with_materials(uuid,uuid,uuid,jsonb,text,integer),
  public.research_claim_uploaded_assessment_with_time_limit(uuid,uuid) to service_role;

notify pgrst, 'reload schema';
commit;
