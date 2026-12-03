begin;

alter table public.research_skill_sources
  drop constraint research_skill_sources_byte_count_check,
  add constraint research_skill_sources_byte_count_check check (byte_count between 1 and 50000000);

update storage.buckets
set file_size_limit = 50000000
where id = 'research-paper-uploads' and file_size_limit < 50000000;

notify pgrst, 'reload schema';
commit;
