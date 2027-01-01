-- Run against an isolated database with the MCP authorization migrations applied.
begin;

insert into auth.users(id, is_anonymous) values ('70000000-0000-4000-8000-000000000001', false);
insert into auth.identities(user_id, provider) values ('70000000-0000-4000-8000-000000000001', 'google');

set local role service_role;
do $$
declare
  owner uuid := '70000000-0000-4000-8000-000000000001';
  client text := 'jumpserve-codex';
  audience text := 'https://jumpserve.example.test/mcp';
  callback text := 'http://127.0.0.1:17651/callback';
  challenge text := repeat('Z',43);
begin
  assert not has_function_privilege('authenticated', 'public.jumpserve_mcp_can_run_hosted_assessments(text,text)', 'execute');
  assert not has_function_privilege('anon', 'public.jumpserve_mcp_exchange_hosted(text,text,text,text,text,text,text,text,boolean,boolean,boolean)', 'execute');

  insert into public.jumpserve_mcp_codes(code_hash,owner_id,client_id,redirect_uri,resource,challenge)
    values (repeat('1',64),owner,client,callback,audience,challenge);
  assert public.jumpserve_mcp_exchange_hosted('authorization_code',repeat('1',64),client,audience,
    repeat('2',64),repeat('3',64),callback,challenge,false,false,true) is null;
  assert public.jumpserve_mcp_exchange_hosted('authorization_code',repeat('1',64),client,audience,
    repeat('2',64),repeat('3',64),callback,challenge,false,false,false) is not distinct from 'share';
  assert not public.jumpserve_mcp_can_run_hosted_assessments(repeat('2',64),audience);
  assert public.jumpserve_mcp_exchange_hosted('refresh_token',repeat('3',64),client,audience,
    repeat('4',64),repeat('5',64),null,null,null,null,true) is null;
  assert public.jumpserve_mcp_actor(repeat('2',64),audience) = owner;

  insert into public.jumpserve_mcp_codes(code_hash,owner_id,client_id,redirect_uri,resource,challenge,run_hosted_assessments)
    values (repeat('6',64),owner,client,callback,audience,challenge,true);
  assert public.jumpserve_mcp_exchange_hosted('authorization_code',repeat('6',64),client,audience,
    repeat('7',64),repeat('8',64),callback,challenge,false,true,true) is null;
  assert public.jumpserve_mcp_exchange_hosted('authorization_code',repeat('6',64),client,audience,
    repeat('7',64),repeat('8',64),callback,challenge,false,false,true) is not distinct from 'share_hosted';
  assert public.jumpserve_mcp_can_run_hosted_assessments(repeat('7',64),audience);
  assert not public.jumpserve_mcp_can_start_training(repeat('7',64),audience);
  assert not public.jumpserve_mcp_can_run_hosted_assessments(repeat('7',64),audience || '/other');

  assert public.jumpserve_mcp_exchange_hosted('refresh_token',repeat('8',64),client,audience,
    repeat('9',64),repeat('a',64),null,null,null,null,null) is not distinct from 'share_hosted';
  assert not public.jumpserve_mcp_can_run_hosted_assessments(repeat('7',64),audience);
  assert public.jumpserve_mcp_can_run_hosted_assessments(repeat('9',64),audience);
  assert public.jumpserve_mcp_exchange_hosted('refresh_token',repeat('a',64),client,audience,
    repeat('b',64),repeat('c',64),null,null,null,null,false) is not distinct from 'share';
  assert not public.jumpserve_mcp_can_run_hosted_assessments(repeat('b',64),audience);
  perform public.jumpserve_mcp_revoke(owner,audience);
  assert public.jumpserve_mcp_actor(repeat('b',64),audience) is null;
end
$$;

rollback;
