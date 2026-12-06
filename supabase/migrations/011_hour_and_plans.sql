-- The 11th Hour (today only) and Let's Make Plans (tomorrow or later) postings.
create table if not exists public.date_posts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('hour', 'plans')),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  note text check (note is null or char_length(note) <= 200),
  created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
create index if not exists date_posts_live_idx on public.date_posts (kind, ends_at);
alter table public.date_posts enable row level security;

-- Members see postings that haven't ended (expired ones disappear on their own).
drop policy if exists "see live posts" on public.date_posts;
create policy "see live posts" on public.date_posts for select
  using (user_id = auth.uid() or public.is_admin()
    or (public.is_approved() and ends_at > now() and not public.is_blocked(user_id)));

-- 11th Hour: must end within the next 24 hours. Plans: must start at least today's end and within 60 days.
drop policy if exists "post a date" on public.date_posts;
create policy "post a date" on public.date_posts for insert
  with check (user_id = auth.uid() and public.is_approved() and ends_at > now()
    and ends_at - starts_at <= interval '24 hours'
    and ((kind = 'hour' and ends_at <= now() + interval '24 hours')
      or (kind = 'plans' and starts_at > now() and starts_at <= now() + interval '60 days')));
drop policy if exists "remove own post" on public.date_posts;
create policy "remove own post" on public.date_posts for delete using (user_id = auth.uid());
