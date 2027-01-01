begin;

alter table public.jumpserve_mcp_codes add column run_hosted_assessments boolean not null default false;
alter table public.jumpserve_mcp_tokens add column run_hosted_assessments boolean not null default false;

create function public.jumpserve_mcp_exchange_hosted(
  p_grant text, p_proof_hash text, p_client text, p_resource text,
  p_access text, p_refresh text, p_redirect text, p_challenge text,
  p_read_sources boolean, p_start_training boolean, p_run_hosted_assessments boolean
) returns text
language plpgsql security definer set search_path = '' as $$
declare
  granted boolean;
  prior_scope text;
begin
  if p_grant = 'authorization_code' then
    select run_hosted_assessments into granted from public.jumpserve_mcp_codes
      where code_hash = p_proof_hash and client_id = p_client and resource = p_resource;
  elsif p_grant = 'refresh_token' then
    select run_hosted_assessments into granted from public.jumpserve_mcp_tokens
      where refresh_hash = p_proof_hash and client_id = p_client and resource = p_resource;
  end if;
  if granted is null or (p_run_hosted_assessments is true and not granted) then return null; end if;

  prior_scope := public.jumpserve_mcp_exchange_training(
    p_grant, p_proof_hash, p_client, p_resource, p_access, p_refresh, p_redirect,
    p_challenge, p_read_sources, p_start_training
  );
  if prior_scope is null then return null; end if;
  if granted and p_run_hosted_assessments is distinct from false then
    update public.jumpserve_mcp_tokens set run_hosted_assessments = true where access_hash = p_access;
    return prior_scope || '_hosted';
  end if;
  return prior_scope;
end
$$;

create function public.jumpserve_mcp_can_run_hosted_assessments(p_access text, p_resource text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.jumpserve_mcp_tokens t
    where t.access_hash = p_access and t.resource = p_resource and t.run_hosted_assessments
      and t.owner_id = public.jumpserve_mcp_actor(p_access, p_resource)
  )
$$;

revoke all on function public.jumpserve_mcp_exchange_hosted(text,text,text,text,text,text,text,text,boolean,boolean,boolean),
  public.jumpserve_mcp_can_run_hosted_assessments(text,text) from public, anon, authenticated;
grant execute on function public.jumpserve_mcp_exchange_hosted(text,text,text,text,text,text,text,text,boolean,boolean,boolean),
  public.jumpserve_mcp_can_run_hosted_assessments(text,text) to service_role;

notify pgrst, 'reload schema';
commit;
