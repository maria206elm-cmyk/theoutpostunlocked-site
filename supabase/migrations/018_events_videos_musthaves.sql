-- Parties & Events (members post, live right away with an optional flyer; the admin can take one down), RSVPs, saved events,
-- saved Let's Make Plans posts, profile videos (public + private, like photos),
-- and Mia's Must-Haves (admin-managed product picks, members only).

-- ===================== Parties & Events =====================
create table if not exists public.events (
  id uuid primary key default gen_random_uuid(),
  host_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  title text not null check (char_length(title) between 3 and 80),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  venue text not null check (char_length(venue) between 2 and 120),
  city text not null check (char_length(city) between 2 and 60),
  state text not null check (char_length(state) between 2 and 30),
  dress_code text check (dress_code is null or char_length(dress_code) <= 80),
  details text not null check (char_length(details) between 10 and 2000),
  flyer_path text,
  flyer_review text not null default 'pending' check (flyer_review in ('pending', 'ok', 'flagged')),
  flyer_notes text,
  status text not null default 'approved' check (status in ('pending', 'approved', 'declined')),
  admin_note text,
  created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
create index if not exists events_live_idx on public.events (status, starts_at);
alter table public.events enable row level security;

-- Members see approved events that haven't ended; hosts see their own; the admin sees all.
drop policy if exists "see events" on public.events;
create policy "see events" on public.events for select
  using (host_id = auth.uid() or public.is_admin()
    or (public.is_approved() and status = 'approved' and ends_at > now() and not public.is_blocked(host_id)));
drop policy if exists "post event" on public.events;
create policy "post event" on public.events for insert
  with check (host_id = auth.uid() and public.is_approved() and starts_at > now()
    and starts_at <= now() + interval '180 days' and ends_at - starts_at <= interval '3 days');
drop policy if exists "admin reviews events" on public.events;
create policy "admin reviews events" on public.events for update
  using (public.is_admin()) with check (public.is_admin());
drop policy if exists "remove own event" on public.events;
create policy "remove own event" on public.events for delete using (host_id = auth.uid() or public.is_admin());

-- Member events go live right away; only the admin can take one down.
create or replace function public.event_status_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- Flyers are checked by AI before members see them (check-event-flyer); flagged ones go to the admin.
  if not public.is_admin() then new.status := 'approved'; new.admin_note := null; new.flyer_review := 'pending'; new.flyer_notes := null; end if;
  return new;
end $$;
drop trigger if exists event_status_lock on public.events;
create trigger event_status_lock before insert on public.events
  for each row execute function public.event_status_lock();

-- Contact details stay off event posts too.
drop trigger if exists block_contact on public.events;
create trigger block_contact before insert or update of title, details, dress_code on public.events
  for each row execute function public.block_contact('title', 'details', 'dress_code');

-- Event flyers: private bucket, files live under <host id>/...
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('event-flyers', 'event-flyers', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
drop policy if exists "event flyers read" on storage.objects;
create policy "event flyers read" on storage.objects for select to authenticated
  using (bucket_id = 'event-flyers' and ((storage.foldername(name))[1] = auth.uid()::text or exists (
    select 1 from public.events e where e.flyer_path = name and (e.flyer_review = 'ok' or public.is_admin()))));
drop policy if exists "event flyers upload" on storage.objects;
create policy "event flyers upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'event-flyers' and (storage.foldername(name))[1] = auth.uid()::text and public.is_approved());
drop policy if exists "event flyers delete" on storage.objects;
create policy "event flyers delete" on storage.objects for delete to authenticated
  using (bucket_id = 'event-flyers' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- RSVPs
create table if not exists public.event_rsvps (
  event_id uuid not null references public.events(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  status text not null default 'going' check (status in ('going', 'interested')),
  created_at timestamptz not null default now(),
  primary key (event_id, user_id)
);
alter table public.event_rsvps enable row level security;
drop policy if exists "see rsvps" on public.event_rsvps;
create policy "see rsvps" on public.event_rsvps for select
  using (user_id = auth.uid() or public.is_admin()
    or (public.is_approved() and exists (select 1 from public.events e where e.id = event_id)));
drop policy if exists "own rsvp" on public.event_rsvps;
create policy "own rsvp" on public.event_rsvps for all
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.is_approved()
    and exists (select 1 from public.events e where e.id = event_id and e.status = 'approved'));

-- Saved events
create table if not exists public.saved_events (
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  event_id uuid not null references public.events(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (owner_id, event_id)
);
alter table public.saved_events enable row level security;
drop policy if exists "own saved events" on public.saved_events;
create policy "own saved events" on public.saved_events for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid() and public.is_approved());

-- ===================== Saved Let's Make Plans posts =====================
create table if not exists public.saved_posts (
  owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  post_id uuid not null references public.date_posts(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (owner_id, post_id)
);
alter table public.saved_posts enable row level security;
drop policy if exists "own saved posts" on public.saved_posts;
create policy "own saved posts" on public.saved_posts for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid() and public.is_approved());

-- ===================== Profile videos =====================
create table if not exists public.profile_videos (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  path text not null unique,
  is_private boolean not null default false,
  is_adult boolean not null default false,
  review text not null default 'ok' check (review in ('pending', 'ok', 'flagged')),
  created_at timestamptz not null default now()
);
create index if not exists profile_videos_user_idx on public.profile_videos (user_id, created_at);
alter table public.profile_videos enable row level security;
drop policy if exists "see allowed videos" on public.profile_videos;
create policy "see allowed videos" on public.profile_videos for select
  using (public.can_see_photo(user_id, is_private) and (user_id = auth.uid() or public.is_admin() or review <> 'flagged'));
drop policy if exists "add own videos" on public.profile_videos;
create policy "add own videos" on public.profile_videos for insert
  with check (user_id = auth.uid() and public.is_approved()
    and (select count(*) from public.profile_videos v where v.user_id = auth.uid()) < 10);
drop policy if exists "edit own videos" on public.profile_videos;
create policy "edit own videos" on public.profile_videos for update
  using (user_id = auth.uid() or public.is_admin()) with check (user_id = auth.uid() or public.is_admin());
drop policy if exists "delete own videos" on public.profile_videos;
create policy "delete own videos" on public.profile_videos for delete using (user_id = auth.uid() or public.is_admin());

-- Members can't mark their own videos reviewed or un-flag them
create or replace function public.video_review_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then
    if tg_op = 'INSERT' then new.review := 'ok';
    elsif not (coalesce(current_setting('outpost.flagging', true), '') = '1' and new.review = 'flagged') then new.review := old.review; end if;
  end if;
  return new;
end $$;
drop trigger if exists video_review_lock on public.profile_videos;
create trigger video_review_lock before insert or update on public.profile_videos
  for each row execute function public.video_review_lock();

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('member-videos', 'member-videos', false, 52428800, array['video/mp4','video/quicktime','video/webm'])
on conflict (id) do nothing;

drop policy if exists "member videos read" on storage.objects;
create policy "member videos read" on storage.objects for select to authenticated
  using (bucket_id = 'member-videos' and exists (
    select 1 from public.profile_videos v where v.path = name and public.can_see_photo(v.user_id, v.is_private)
      and (v.user_id = auth.uid() or public.is_admin() or v.review <> 'flagged')));
drop policy if exists "member videos upload" on storage.objects;
create policy "member videos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'member-videos' and (storage.foldername(name))[1] = auth.uid()::text and public.is_approved());
drop policy if exists "member videos delete" on storage.objects;
create policy "member videos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'member-videos' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- Members can report a video; the admin sees flagged ones
create or replace function public.flag_video(vid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_approved() then return; end if;
  perform set_config('outpost.flagging', '1', true);
  update public.profile_videos set review = 'flagged' where id = vid and user_id <> auth.uid();
  perform set_config('outpost.flagging', '', true);
end $$;
grant execute on function public.flag_video(uuid) to authenticated;

-- ===================== Mia's Must-Haves =====================
create table if not exists public.must_haves (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 2 and 80),
  category text check (category is null or char_length(category) <= 40),
  blurb text check (blurb is null or char_length(blurb) <= 1000),
  link text check (link is null or link ~ '^https://'),
  sort int not null default 0,
  live boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.must_haves enable row level security;
drop policy if exists "members see must haves" on public.must_haves;
create policy "members see must haves" on public.must_haves for select
  using (public.is_admin() or (public.is_approved() and live));
drop policy if exists "admin manages must haves" on public.must_haves;
create policy "admin manages must haves" on public.must_haves for all
  using (public.is_admin()) with check (public.is_admin());

-- First pick (hidden until Mia writes her words and adds her affiliate link)
insert into public.must_haves (name, category, sort, live)
select 'Wisp', 'Sexual health', 1, false
where not exists (select 1 from public.must_haves where name = 'Wisp');
