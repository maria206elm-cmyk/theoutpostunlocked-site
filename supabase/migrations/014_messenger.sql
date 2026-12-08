-- Messenger v1: text-only private messages between approved members, live updates, unread counts.
create table if not exists public.messages (
  id bigint generated always as identity primary key,
  sender_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now(),
  read_at timestamptz,
  check (sender_id <> recipient_id)
);
create index if not exists messages_inbox on public.messages (recipient_id, read_at);
create index if not exists messages_pair on public.messages (sender_id, recipient_id, created_at);
alter table public.messages enable row level security;

-- Who may message whom. Today: two approved members who haven't blocked each other.
-- When men join (Jan 1): men may only reply to a couple who wrote first, and never reach solo women.
create or replace function public.can_message(other uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_approved()
    and other <> auth.uid()
    and exists (select 1 from public.applications a where a.id = other and a.status = 'approved')
    and not public.is_blocked(other);
$$;

drop policy if exists "members read own messages" on public.messages;
create policy "members read own messages" on public.messages for select
  using (sender_id = auth.uid() or recipient_id = auth.uid());
drop policy if exists "members send messages" on public.messages;
create policy "members send messages" on public.messages for insert
  with check (sender_id = auth.uid() and read_at is null and public.can_message(recipient_id));

create or replace function public.mark_read(other uuid)
returns void language sql security definer set search_path = public as $$
  update public.messages set read_at = now()
  where recipient_id = auth.uid() and sender_id = other and read_at is null;
$$;

create or replace function public.my_conversations()
returns table (other_id uuid, username text, last_body text, last_at timestamptz, last_mine boolean, unread int)
language sql stable security definer set search_path = public as $$
  with m as (
    select *, case when sender_id = auth.uid() then recipient_id else sender_id end as other
    from public.messages where sender_id = auth.uid() or recipient_id = auth.uid()
  ), l as (
    select distinct on (other) other, body, created_at, sender_id = auth.uid() as mine
    from m order by other, created_at desc
  )
  select l.other, a.username, l.body, l.created_at, l.mine,
    (select count(*)::int from m where m.other = l.other and m.recipient_id = auth.uid() and m.read_at is null)
  from l join public.applications a on a.id = l.other
  where not public.is_blocked(l.other)
  order by l.created_at desc;
$$;

-- Live delivery
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'messages') then
    alter publication supabase_realtime add table public.messages;
  end if;
end $$;
