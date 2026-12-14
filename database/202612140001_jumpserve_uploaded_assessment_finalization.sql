begin;

create function public.research_claim_uploaded_finalization(p_assessment uuid, p_lease uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs;
begin
  if p_lease is null then return false; end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('research-autonomy-v1', 0));
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment for update;
  if not found then return false; end if;
  if run.status = 'running' and run.lease_expires_at > clock_timestamp() then
    return coalesce(run.lease_id = p_lease, false);
  end if;
  if run.status not in ('failed', 'running') or run.guidance_version_id is null
      or run.generator_result_id is not null or not run.primary_claims_required
      or not exists (select 1 from public.research_uploaded_assessment_claims where assessment_id = p_assessment) then
    return false;
  end if;
  update public.research_uploaded_assessment_runs
    set status = 'running', lease_id = p_lease, lease_expires_at = clock_timestamp() + interval '15 minutes',
        finished_at = null, milestones = (milestones - 'saving') || jsonb_build_object('validating', clock_timestamp())
    where assessment_id = p_assessment;
  return true;
end
$$;

revoke all on function public.research_claim_uploaded_finalization(uuid,uuid) from public, anon, authenticated;
grant execute on function public.research_claim_uploaded_finalization(uuid,uuid) to service_role;

notify pgrst, 'reload schema';
commit;
