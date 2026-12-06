-- Member tools modeled on SDC's Settings: likes / dislikes, friends, blocklist,
-- private notes, saved profiles, privacy + notification switches, second location,
-- hide profile, and bug reports.

-- ---------- profile additions ----------
alter table public.profiles add column if not exists hidden boolean not null default false;
alter table public.profiles add column if not exists city2 text;
alter table public.profiles add column if not exists country2 text;

-- ---------- blocklist ----------
create table if not exists public.member_blocks (
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
alter table public.member_blocks add column if not exists blocked_username text;
alter table public.member_blocks enable row level security;
-- Blocked profiles are hidden from the blocker, so keep their username here for the Blocklist.
create or replace function public.member_blocks_name()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  select username into new.blocked_username from public.applications where id = new.blocked_id;
  return new;
end $$;
drop trigger if exists member_blocks_name on public.member_blocks;
create trigger member_blocks_name before insert on public.member_blocks
  for each row execute function public.member_blocks_name();
drop policy if exists "own blocks" on public.member_blocks;
create policy "own blocks" on public.member_blocks for all
  using (blocker_id = auth.uid()) with check (blocker_id = auth.uid() and public.is_approved());

-- true when either member has blocked the other
create or replace function public.is_blocked(other uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.member_blocks b
    where (b.blocker_id = auth.uid() and b.blocked_id = other)
       or (b.blocker_id = other and b.blocked_id = auth.uid()));
$$;

-- Hidden profiles and blocked members drop out of everyone else's view.
drop policy if exists "approved members see completed profiles" on public.profiles;
create policy "approved members see completed profiles" on public.profiles for select
  using (id = auth.uid() or public.is_admin()
    or (public.is_approved() and completed and not hidden and not public.is_blocked(id)));

-- ---------- likes / dislikes ----------
create table if not exists public.member_likes (
  liker_id uuid not null references auth.users(id) on delete cascade,
  liked_id uuid not null references auth.users(id) on delete cascade,
  is_like boolean not null default true,         -- false = dislike (hidden from my browse)
  created_at timestamptz not null default now(),
  primary key (liker_id, liked_id),
  check (liker_id <> liked_id)
);
alter table public.member_likes enable row level security;
-- I see everything I chose; I see who LIKED me (never who disliked me).
drop policy if exists "read likes" on public.member_likes;
create policy "read likes" on public.member_likes for select
  using (liker_id = auth.uid() or (liked_id = auth.uid() and is_like and not public.is_blocked(liker_id)));
drop policy if exists "add likes" on public.member_likes;
create policy "add likes" on public.member_likes for insert
  with check (liker_id = auth.uid() and public.is_approved());
drop policy if exists "change likes" on public.member_likes;
create policy "change likes" on public.member_likes for update
  using (liker_id = auth.uid()) with check (liker_id = auth.uid());
drop policy if exists "remove likes" on public.member_likes;
create policy "remove likes" on public.member_likes for delete using (liker_id = auth.uid());

-- ---------- friends ----------
create table if not exists public.friendships (
  requester_id uuid not null references auth.users(id) on delete cascade,
  addressee_id uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz not null default now(),
  primary key (requester_id, addressee_id),
  check (requester_id <> addressee_id)
);
alter table public.friendships enable row level security;
drop policy if exists "read friendships" on public.friendships;
create policy "read friendships" on public.friendships for select
  using (requester_id = auth.uid() or addressee_id = auth.uid());
drop policy if exists "send friend request" on public.friendships;
create policy "send friend request" on public.friendships for insert
  with check (requester_id = auth.uid() and status = 'pending' and public.is_approved()
    and not public.is_blocked(addressee_id));
drop policy if exists "accept friend request" on public.friendships;
create policy "accept friend request" on public.friendships for update
  using (addressee_id = auth.uid()) with check (addressee_id = auth.uid());
drop policy if exists "remove friendship" on public.friendships;
create policy "remove friendship" on public.friendships for delete
  using (requester_id = auth.uid() or addressee_id = auth.uid());

-- ---------- private notes ----------
create table if not exists public.member_notes (
  owner_id uuid not null references auth.users(id) on delete cascade,
  about_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(body) <= 2000),
  updated_at timestamptz not null default now(),
  primary key (owner_id, about_id)
);
alter table public.member_notes enable row level security;
drop policy if exists "own notes" on public.member_notes;
create policy "own notes" on public.member_notes for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid() and public.is_approved());

-- ---------- saved profiles ----------
create table if not exists public.saved_profiles (
  owner_id uuid not null references auth.users(id) on delete cascade,
  saved_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (owner_id, saved_id)
);
alter table public.saved_profiles enable row level security;
drop policy if exists "own saved" on public.saved_profiles;
create policy "own saved" on public.saved_profiles for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid() and public.is_approved());

-- ---------- privacy, notifications, distance unit ----------
create table if not exists public.member_settings (
  id uuid primary key references auth.users(id) on delete cascade,
  privacy jsonb not null default '{}'::jsonb,
  notify jsonb not null default '{}'::jsonb,
  unit text not null default 'mi' check (unit in ('mi', 'km')),
  updated_at timestamptz not null default now()
);
alter table public.member_settings enable row level security;
drop policy if exists "own settings" on public.member_settings;
create policy "own settings" on public.member_settings for all
  using (id = auth.uid()) with check (id = auth.uid());

-- ---------- bug reports ----------
create table if not exists public.bug_reports (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body text not null check (char_length(body) between 5 and 4000),
  device text,
  page text,
  created_at timestamptz not null default now()
);
alter table public.bug_reports enable row level security;
drop policy if exists "send bug report" on public.bug_reports;
create policy "send bug report" on public.bug_reports for insert with check (user_id = auth.uid());
drop policy if exists "admin reads bug reports" on public.bug_reports;
create policy "admin reads bug reports" on public.bug_reports for select
  using (user_id = auth.uid() or public.is_admin());
