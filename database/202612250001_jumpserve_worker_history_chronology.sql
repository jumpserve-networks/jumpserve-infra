begin;

create view public.research_uploaded_worker_history_chronological
with (security_invoker = true) as
select assessment_id, id, (event->>'at')::timestamptz as occurred_at, event
from public.research_uploaded_worker_history;

revoke all on public.research_uploaded_worker_history_chronological from public, anon, authenticated, service_role;
grant select on public.research_uploaded_worker_history_chronological to service_role;

notify pgrst, 'reload schema';
commit;
