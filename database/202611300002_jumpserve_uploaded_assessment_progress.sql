begin;

alter table public.research_uploaded_assessment_runs
  add column milestones jsonb not null default '{}'::jsonb;

create function public.research_record_uploaded_assessment_milestone(
  p_assessment uuid, p_lease uuid, p_stage text
)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if p_stage is null or p_stage not in (
    'provisioning', 'preparing_worker', 'generating', 'collecting', 'validating', 'saving'
  ) then
    raise exception 'Unknown assessment milestone' using errcode = '22023';
  end if;

  update public.research_uploaded_assessment_runs
    set milestones = milestones || jsonb_build_object(p_stage, clock_timestamp())
    where assessment_id = p_assessment and lease_id = p_lease
      and status = 'running' and lease_expires_at > clock_timestamp()
      and not (milestones ? p_stage);
  if found then return true; end if;

  return exists (
    select 1 from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease
      and status = 'running' and lease_expires_at > clock_timestamp()
      and milestones ? p_stage
  );
end
$$;

revoke all on function public.research_record_uploaded_assessment_milestone(uuid,uuid,text)
  from public, anon, authenticated;
grant execute on function public.research_record_uploaded_assessment_milestone(uuid,uuid,text)
  to service_role;

notify pgrst, 'reload schema';
commit;
