begin;

-- Stored generated columns backfill saved bundles and stay in sync on writes.
-- A missing legacy claim array leaves the counts unknown.
alter table public.research_skill_submissions
  add column reproduced_claim_count integer generated always as (
    case when jsonb_typeof(bundle->'claims') = 'array' then
      jsonb_array_length(jsonb_path_query_array(bundle, 'strict $.claims[*] ? (@.outcome == "reproduced")'))
    end
  ) stored,
  add column discrepant_claim_count integer generated always as (
    case when jsonb_typeof(bundle->'claims') = 'array' then
      jsonb_array_length(jsonb_path_query_array(bundle, 'strict $.claims[*] ? (@.outcome == "discrepant")'))
    end
  ) stored,
  add column inconclusive_claim_count integer generated always as (
    case when jsonb_typeof(bundle->'claims') = 'array' then
      jsonb_array_length(jsonb_path_query_array(bundle, 'strict $.claims[*] ? (@.outcome == "inconclusive")'))
    end
  ) stored,
  add column untested_claim_count integer generated always as (
    case when jsonb_typeof(bundle->'claims') = 'array' then
      jsonb_array_length(jsonb_path_query_array(bundle, 'strict $.claims[*] ? (@.outcome == "untested")'))
    end
  ) stored;

notify pgrst, 'reload schema';
commit;
