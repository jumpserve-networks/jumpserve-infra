begin;

create function public.research_skill_instruction_history()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(to_jsonb(revision) order by revision.role, revision.version_number desc), '[]'::jsonb)
  from (
    select v.role, v.version_id, v.version_number,
      p.first_published_at, p.last_published_at,
      coalesce(s.active_version_id = v.version_id, false) as active
    from public.research_skill_instruction_versions v
    join public.research_skill_instruction_settings s using (role)
    join (
      select role, version_id, min(published_at) as first_published_at, max(published_at) as last_published_at
      from public.research_skill_instruction_publications
      group by role, version_id
    ) p using (role, version_id)
  ) revision;
$$;

revoke all on function public.research_skill_instruction_history() from public, anon, authenticated, service_role;
grant execute on function public.research_skill_instruction_history() to service_role;

notify pgrst, 'reload schema';
commit;
