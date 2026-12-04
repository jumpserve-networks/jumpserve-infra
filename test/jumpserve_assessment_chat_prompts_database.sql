-- Run in an isolated PostgreSQL database after applying the chat prompt migration.
begin;

do $$
declare
  browser_role text;
begin
  if not (select relrowsecurity from pg_class where oid = 'public.research_assessment_chat_prompts'::regclass) then
    raise exception 'Expected row-level security on the prompt table';
  end if;
  foreach browser_role in array array['anon', 'authenticated'] loop
    if has_table_privilege(browser_role, 'public.research_assessment_chat_prompts', 'select,insert,update,delete') then
      raise exception 'Browser roles must use the server prompt endpoint';
    end if;
  end loop;
  if has_table_privilege('service_role', 'public.research_assessment_chat_prompts', 'insert,update,delete') then
    raise exception 'The web runtime requires read access only';
  end if;

  update public.research_assessment_chat_prompts set prompt = E'Updated question\nSecond line' where step = 'results';
  begin
    update public.research_assessment_chat_prompts set prompt = E' \n\t' where step = 'results';
    raise exception 'Expected whitespace-only drafts to be rejected';
  exception when check_violation then null;
  end;
end
$$;

set local role service_role;
do $$
declare
  steps text[];
begin
  select array_agg(step order by step) into steps from public.research_assessment_chat_prompts;
  if steps is distinct from array['breakdown', 'execution', 'implementation', 'results', 'upload'] then
    raise exception 'Expected one starter prompt for each assessment step';
  end if;
  if (select prompt from public.research_assessment_chat_prompts where step = 'results')
      is distinct from E'Updated question\nSecond line' then
    raise exception 'The server role did not read the current multiline draft';
  end if;
end
$$;

rollback;
