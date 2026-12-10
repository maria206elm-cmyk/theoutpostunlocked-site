-- Messenger tools (SDC-style): group chats (up to 10, friends only), templates, folders,
-- hide chats, and message search.

-- ===== Group chats =====
create table if not exists public.chat_groups (
  id bigint generated always as identity primary key,
  name text not null check (char_length(btrim(name)) between 1 and 60),
  created_by uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
create table if not exists public.chat_group_members (
  group_id bigint not null references public.chat_groups(id) on delete cascade,
  member_id uuid not null references auth.users(id) on delete cascade,
  added_at timestamptz not null default now(),
  last_read_at timestamptz not null default now(),
  primary key (group_id, member_id)
);
create table if not exists public.group_messages (
  id bigint generated always as identity primary key,
  group_id bigint not null references public.chat_groups(id) on delete cascade,
  sender_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body text not null check (char_length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index if not exists group_messages_g on public.group_messages (group_id, created_at);
alter table public.chat_groups enable row level security;
alter table public.chat_group_members enable row level security;
alter table public.group_messages enable row level security;

create or replace function public.is_group_member(g bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.chat_group_members where group_id = g and member_id = auth.uid());
$$;

drop policy if exists "group members read group" on public.chat_groups;
create policy "group members read group" on public.chat_groups for select using (public.is_group_member(id));
drop policy if exists "group members read members" on public.chat_group_members;
create policy "group members read members" on public.chat_group_members for select using (public.is_group_member(group_id));
drop policy if exists "leave group" on public.chat_group_members;
create policy "leave group" on public.chat_group_members for delete using (member_id = auth.uid());
drop policy if exists "group members read messages" on public.group_messages;
create policy "group members read messages" on public.group_messages for select using (public.is_group_member(group_id));
drop policy if exists "group members send" on public.group_messages;
create policy "group members send" on public.group_messages for insert
  with check (sender_id = auth.uid() and public.is_approved() and public.is_group_member(group_id));

drop trigger if exists block_contact on public.group_messages;
create trigger block_contact before insert or update of body on public.group_messages
  for each row execute function public.block_contact('body');

-- Start a group: up to 10 accounts including you; you may only add accepted friends.
create or replace function public.create_group(p_name text, p_members uuid[])
returns bigint language plpgsql security definer set search_path = public as $$
declare g bigint; m uuid; ids uuid[];
begin
  if not public.is_approved() then raise exception 'not_approved'; end if;
  select coalesce(array_agg(distinct x), '{}') into ids from unnest(p_members) x where x <> auth.uid();
  if array_length(ids, 1) is null then raise exception 'no_members'; end if;
  if array_length(ids, 1) + 1 > 10 then raise exception 'too_many' using hint = 'A group can have up to 10 members.'; end if;
  foreach m in array ids loop
    if not exists (select 1 from public.friendships f where f.status = 'accepted'
        and ((f.requester_id = auth.uid() and f.addressee_id = m) or (f.addressee_id = auth.uid() and f.requester_id = m)))
      or public.is_blocked(m)
      or not exists (select 1 from public.applications a where a.id = m and a.status = 'approved') then
      raise exception 'not_friend' using hint = 'You can only add members on your Friends list.';
    end if;
  end loop;
  insert into public.chat_groups (name, created_by) values (btrim(p_name), auth.uid()) returning id into g;
  insert into public.chat_group_members (group_id, member_id) values (g, auth.uid());
  insert into public.chat_group_members (group_id, member_id) select g, x from unnest(ids) x;
  return g;
end $$;

create or replace function public.mark_group_read(g bigint)
returns void language sql security definer set search_path = public as $$
  update public.chat_group_members set last_read_at = now() where group_id = g and member_id = auth.uid();
$$;

create or replace function public.my_groups()
returns table (id bigint, name text, members int, member_names text, last_body text, last_at timestamptz, last_sender text, unread int)
language sql stable security definer set search_path = public as $$
  select g.id, g.name,
    (select count(*)::int from public.chat_group_members x where x.group_id = g.id),
    (select string_agg(a.username, ', ' order by a.username) from public.chat_group_members x join public.applications a on a.id = x.member_id
      where x.group_id = g.id and x.member_id <> auth.uid()),
    l.body, l.created_at, la.username,
    (select count(*)::int from public.group_messages gm where gm.group_id = g.id and gm.sender_id <> auth.uid() and gm.created_at > me.last_read_at)
  from public.chat_group_members me
  join public.chat_groups g on g.id = me.group_id
  left join lateral (select body, created_at, sender_id from public.group_messages gm where gm.group_id = g.id order by created_at desc limit 1) l on true
  left join public.applications la on la.id = l.sender_id
  where me.member_id = auth.uid()
  order by coalesce(l.created_at, g.created_at) desc;
$$;

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'group_messages') then
    alter publication supabase_realtime add table public.group_messages;
  end if;
end $$;

-- ===== Templates =====
create table if not exists public.msg_templates (
  id bigint generated always as identity primary key,
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (char_length(btrim(title)) between 1 and 40),
  body text not null check (char_length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);
alter table public.msg_templates enable row level security;
drop policy if exists "own templates" on public.msg_templates;
create policy "own templates" on public.msg_templates for all using (owner = auth.uid()) with check (owner = auth.uid());
drop trigger if exists block_contact on public.msg_templates;
create trigger block_contact before insert or update of body on public.msg_templates
  for each row execute function public.block_contact('body');

-- ===== Folders (one folder per chat) =====
create table if not exists public.msg_folders (
  id bigint generated always as identity primary key,
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 1 and 30),
  created_at timestamptz not null default now(),
  unique (owner, name)
);
create table if not exists public.msg_folder_items (
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  folder_id bigint not null references public.msg_folders(id) on delete cascade,
  other_id uuid references auth.users(id) on delete cascade,
  group_id bigint references public.chat_groups(id) on delete cascade,
  check ((other_id is null) <> (group_id is null))
);
create unique index if not exists msg_folder_items_other on public.msg_folder_items (owner, other_id) where other_id is not null;
create unique index if not exists msg_folder_items_group on public.msg_folder_items (owner, group_id) where group_id is not null;
alter table public.msg_folders enable row level security;
alter table public.msg_folder_items enable row level security;
drop policy if exists "own folders" on public.msg_folders;
create policy "own folders" on public.msg_folders for all using (owner = auth.uid()) with check (owner = auth.uid());
drop policy if exists "own folder items" on public.msg_folder_items;
create policy "own folder items" on public.msg_folder_items for all using (owner = auth.uid())
  with check (owner = auth.uid() and exists (select 1 from public.msg_folders f where f.id = folder_id and f.owner = auth.uid()));

-- ===== Hidden chats (come back when a new message arrives) =====
create table if not exists public.msg_hidden (
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  other_id uuid references auth.users(id) on delete cascade,
  group_id bigint references public.chat_groups(id) on delete cascade,
  hidden_at timestamptz not null default now(),
  check ((other_id is null) <> (group_id is null))
);
create unique index if not exists msg_hidden_other on public.msg_hidden (owner, other_id) where other_id is not null;
create unique index if not exists msg_hidden_group on public.msg_hidden (owner, group_id) where group_id is not null;
alter table public.msg_hidden enable row level security;
drop policy if exists "own hidden" on public.msg_hidden;
create policy "own hidden" on public.msg_hidden for all using (owner = auth.uid()) with check (owner = auth.uid());

-- ===== Search inside my messages =====
create or replace function public.search_my_messages(q text)
returns table (other_id uuid, group_id bigint)
language sql stable security definer set search_path = public as $$
  select distinct case when m.sender_id = auth.uid() then m.recipient_id else m.sender_id end, null::bigint
  from public.messages m
  where (m.sender_id = auth.uid() or m.recipient_id = auth.uid()) and char_length(btrim(q)) >= 2 and m.body ilike '%' || btrim(q) || '%'
  union
  select distinct null::uuid, gm.group_id from public.group_messages gm
  where public.is_group_member(gm.group_id) and char_length(btrim(q)) >= 2 and gm.body ilike '%' || btrim(q) || '%';
$$;
