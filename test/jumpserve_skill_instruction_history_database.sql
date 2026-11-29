-- Run in an isolated PostgreSQL database with the skill instruction migrations applied.
begin;

do $$
declare
  baseline record;
  next_revision record;
  history jsonb;
  revisions jsonb;
  revision jsonb;
begin
  select * into strict baseline from public.research_skill_get_instructions('generator');
  insert into public.research_skill_instruction_versions(role, instructions)
    values ('generator', 'Unpublished Generator candidate');
  insert into public.research_skill_instruction_versions(role, instructions)
    values ('generator', 'Reviewed Generator instructions') returning * into next_revision;
  perform public.research_skill_activate_instructions('generator', next_revision.version_id, next_revision.sha256, baseline.version_id);
  perform public.research_skill_activate_instructions('generator', baseline.version_id, baseline.sha256, next_revision.version_id);

  history := public.research_skill_instruction_history();
  select jsonb_agg(entry order by position) into revisions
    from jsonb_array_elements(history) with ordinality as items(entry, position)
    where entry->>'role' = 'generator';
  if jsonb_array_length(history) <> 4 or jsonb_array_length(revisions) <> 2
    or revisions->0->>'version_id' <> next_revision.version_id::text
    or (revisions->0->>'version_number')::integer <> next_revision.version_number
    or revisions->0->'active' <> 'false'::jsonb
    or revisions->1->>'version_id' <> baseline.version_id::text
    or revisions->1->'active' <> 'true'::jsonb
    or (revisions->1->>'last_published_at')::timestamptz <= (revisions->1->>'first_published_at')::timestamptz then
    raise exception 'Expected published versions in descending order with the rolled-back revision active';
  end if;

  for revision in select entry from jsonb_array_elements(history) as items(entry) loop
    if revision - array['role','version_id','version_number','first_published_at','last_published_at','active'] <> '{}'::jsonb then
      raise exception 'History included fields outside the revision metadata projection';
    end if;
  end loop;
  if has_function_privilege('anon', 'public.research_skill_instruction_history()', 'execute')
    or has_function_privilege('authenticated', 'public.research_skill_instruction_history()', 'execute') then
    raise exception 'A browser role can execute the server-only history query';
  end if;
end
$$;

set local role service_role;
do $$
begin
  if jsonb_array_length(public.research_skill_instruction_history()) <> 4 then
    raise exception 'The server role cannot read the published history';
  end if;
end
$$;

rollback;
