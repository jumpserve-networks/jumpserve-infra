begin;

create table public.research_assessment_chat_prompts (
  step text primary key check (step in ('upload', 'breakdown', 'implementation', 'execution', 'results')),
  prompt text not null check (char_length(prompt) between 1 and 4000 and prompt ~ '[^[:space:]]')
);

alter table public.research_assessment_chat_prompts enable row level security;
revoke all on public.research_assessment_chat_prompts from public, anon, authenticated, service_role;
grant select on public.research_assessment_chat_prompts to service_role;

insert into public.research_assessment_chat_prompts (step, prompt)
values
  ('upload', 'What paper was assessed, and what source information was recorded?'),
  ('breakdown', $prompt$From the supplied paper records, identify the 6 most important primary claims in the paper.
For each claim, write it in 10 words or less, then give the AI testing status using only the evidence provided.
Make it visibly easy to scan in a simple two-column table: Claim | AI testing status.
Keep it to max 6 claims, avoid subclaims, and use concise status labels like:
• Well tested locally
• Partially tested; local evidence only
• Incomplete coverage
• Outside excerpt / not fully covered
Do not add extra explanation unless needed for clarity.$prompt$),
  ('implementation', 'How do the experiment steps test the paper’s claims?'),
  ('execution', 'What setup and prerequisites were recorded for these experiments?'),
  ('results', 'What did the experiments find, and which claims remain uncertain or untested?');

notify pgrst, 'reload schema';
commit;
