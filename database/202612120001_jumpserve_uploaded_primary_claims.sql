begin;

alter table public.research_uploaded_assessment_runs
  add column primary_claims_required boolean not null default false;

create table public.research_uploaded_assessment_claims (
  assessment_id uuid not null references public.research_uploaded_assessment_runs(assessment_id) on delete cascade,
  claim_id text not null check (claim_id ~ '^[a-zA-Z0-9][a-zA-Z0-9_-]{0,39}$'),
  page integer not null check (page between 1 and 10000),
  claim text not null,
  scope text not null,
  criterion text not null,
  recorded_at timestamptz not null default clock_timestamp(),
  evaluation jsonb check (evaluation is null or jsonb_typeof(evaluation) = 'object'),
  primary key (assessment_id, claim_id)
);

alter table public.research_uploaded_assessment_claims enable row level security;
revoke all on public.research_uploaded_assessment_claims from public, anon, authenticated, service_role;
grant select on public.research_uploaded_assessment_claims to service_role;

create function public.research_claim_uploaded_assessment_with_claims(p_lease uuid, p_guidance uuid)
returns table (assessment_id uuid, owner_id uuid, guidance_version_id uuid)
language plpgsql security definer set search_path = '' as $$
declare claimed uuid;
begin
  select c.assessment_id into claimed from public.research_claim_uploaded_assessment(p_lease, p_guidance, true) c;
  if not found then return; end if;
  return query
  update public.research_uploaded_assessment_runs r set primary_claims_required = true
    where r.assessment_id = claimed
    returning r.assessment_id, r.owner_id, r.guidance_version_id;
end
$$;

create function public.research_record_uploaded_primary_claims(p_assessment uuid, p_lease uuid, p_inventory jsonb)
returns boolean language plpgsql security definer set search_path = '' as $$
declare inventory jsonb;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('research-autonomy-v1', 0));
  perform 1 from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease and status = 'running'
      and primary_claims_required and lease_expires_at > clock_timestamp() for update;
  if not found then return false; end if;
  if jsonb_typeof(p_inventory) is distinct from 'array' then return false; end if;
  if jsonb_array_length(p_inventory) not between 1 and 100 then return false; end if;

  select jsonb_agg(jsonb_build_object('id', claim_id, 'page', page, 'claim', claim,
      'scope', scope, 'criterion', criterion) order by claim_id)
    into inventory from public.research_uploaded_assessment_claims where assessment_id = p_assessment;
  if inventory is not null then
    return inventory = (select jsonb_agg(value order by value->>'id') from jsonb_array_elements(p_inventory));
  end if;
  insert into public.research_uploaded_assessment_claims(assessment_id, claim_id, page, claim, scope, criterion)
    select p_assessment, id, page, claim, scope, criterion
    from jsonb_to_recordset(p_inventory) as t(id text, page integer, claim text, scope text, criterion text);
  return true;
end
$$;

create function public.research_check_uploaded_primary_claims()
returns trigger language plpgsql set search_path = '' as $$
begin
  if (new.primary_claims_required and not exists (select 1 from public.research_uploaded_assessment_claims
      where assessment_id = new.assessment_id)) or
    exists (select 1 from public.research_uploaded_assessment_claims
      where assessment_id = new.assessment_id and evaluation is null) then
    raise exception 'The primary claim inventory has unresolved records.';
  end if;
  return new;
end
$$;

-- Existing runs without a checkpoint can finish through their original API.
create trigger research_require_uploaded_primary_claims
before update of status on public.research_uploaded_assessment_runs
for each row when (old.status = 'running' and new.status = 'completed')
execute function public.research_check_uploaded_primary_claims();

create function public.research_finish_uploaded_assessment_with_claims(
  p_assessment uuid, p_lease uuid, p_hash text, p_bundle jsonb, p_coverage jsonb
)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  run public.research_uploaded_assessment_runs;
  result_id uuid;
  record_count integer;
begin
  perform pg_advisory_xact_lock_shared(hashtextextended('research-autonomy-v1', 0));
  select * into run from public.research_uploaded_assessment_runs
    where assessment_id = p_assessment and lease_id = p_lease for update;
  if not found or run.status not in ('running', 'completed') then return null; end if;
  if run.status = 'running' and run.lease_expires_at <= clock_timestamp() then return null; end if;

  if jsonb_typeof(p_coverage) is distinct from 'array' then return null; end if;
  select count(*) into record_count from public.research_uploaded_assessment_claims where assessment_id = p_assessment;
  if record_count = 0 or record_count <> jsonb_array_length(p_coverage) or
      record_count <> (select count(distinct value->>'id') from jsonb_array_elements(p_coverage)) then
    return null;
  end if;
  if exists (
    select 1 from public.research_uploaded_assessment_claims c
    left join jsonb_array_elements(p_coverage) e on e.value->>'id' = c.claim_id
    left join jsonb_array_elements(p_bundle->'claims') b on b.value->>'id' = c.claim_id
    where c.assessment_id = p_assessment and (
      e.value is null or b.value is null or e.value->>'outcome' is distinct from b.value->>'outcome'
      or c.page::text is distinct from b.value->>'page' or c.claim is distinct from b.value->>'claim'
      or c.criterion is distinct from b.value->>'criterion'
      or (c.evaluation is not null and c.evaluation is distinct from e.value))
  ) then
    return null;
  end if;

  if run.status = 'running' then
    update public.research_uploaded_assessment_claims c set evaluation = e.value
      from jsonb_array_elements(p_coverage) e where c.assessment_id = p_assessment and c.claim_id = e.value->>'id';
  end if;
  result_id := public.research_finish_uploaded_assessment(p_assessment, p_lease, p_hash, p_bundle);
  if result_id is null and run.status = 'running' then
    raise exception 'The assessment result could not be saved.';
  end if;
  return result_id;
end
$$;

revoke all on function public.research_claim_uploaded_assessment_with_claims(uuid,uuid),
  public.research_record_uploaded_primary_claims(uuid,uuid,jsonb),
  public.research_check_uploaded_primary_claims(),
  public.research_finish_uploaded_assessment_with_claims(uuid,uuid,text,jsonb,jsonb) from public, anon, authenticated;
grant execute on function public.research_claim_uploaded_assessment_with_claims(uuid,uuid),
  public.research_record_uploaded_primary_claims(uuid,uuid,jsonb),
  public.research_finish_uploaded_assessment_with_claims(uuid,uuid,text,jsonb,jsonb) to service_role;

notify pgrst, 'reload schema';
commit;
