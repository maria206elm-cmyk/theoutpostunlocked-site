-- "Interested & available" on The Eleventh Hour and Let's Make Plans postings.
-- The responder can add one optional line; the poster gets a notification.
begin;

create table if not exists public.post_responses (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.date_posts(id) on delete cascade,
  responder_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  note text check (note is null or char_length(note) <= 140),
  created_at timestamptz not null default now(),
  unique (post_id, responder_id)
);
alter table public.post_responses enable row level security;

drop policy if exists "respond to a live post" on public.post_responses;
create policy "respond to a live post" on public.post_responses for insert
  with check (responder_id = auth.uid() and public.is_approved()
    and exists (select 1 from public.date_posts p where p.id = post_id and p.user_id <> auth.uid() and p.ends_at > now()));
drop policy if exists "see own responses" on public.post_responses;
create policy "see own responses" on public.post_responses for select
  using (responder_id = auth.uid() or public.is_admin()
    or exists (select 1 from public.date_posts p where p.id = post_id and p.user_id = auth.uid()));
drop policy if exists "take back a response" on public.post_responses;
create policy "take back a response" on public.post_responses for delete using (responder_id = auth.uid());

drop trigger if exists block_contact on public.post_responses;
create trigger block_contact before insert or update of note on public.post_responses
  for each row execute function public.block_contact('note');

commit;
