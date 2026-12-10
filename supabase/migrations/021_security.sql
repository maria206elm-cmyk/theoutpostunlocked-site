-- Security fixes (audit of Dec 10, 2026). Run this BEFORE publishing the matching page + function changes.
-- Everything runs as one transaction: if any part fails, nothing changes.
begin;

-- Is this request coming from an ordinary visitor or member (not the admin, not our own server)?
create or replace function public.is_untrusted()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(auth.role(), '') in ('anon', 'authenticated') and not coalesce(public.is_admin(), false);
$$;

-- ========== 1 + 3. ZIP code and map point: only the member can read their own ==========
-- Limits are shown on profiles from now on (saved as her.lims). Answers saved earlier under the
-- "private" label (her.limits) stay private until the member saves their profile again.
create table if not exists public.member_private (
  id uuid primary key references auth.users(id) on delete cascade,
  zip text, lat double precision, lng double precision,
  limits jsonb not null default '{}'::jsonb
);
alter table public.member_private enable row level security;
revoke all on public.member_private from anon;
grant select, insert, update on public.member_private to authenticated;
drop policy if exists "own private details" on public.member_private;
create policy "own private details" on public.member_private for all
  using (id = auth.uid()) with check (id = auth.uid() and public.is_approved());

-- Move what is already saved, then wipe it from the profile everyone can read
insert into public.member_private (id, zip, lat, lng, limits)
  select id, zip, lat, lng, coalesce(her -> 'limits', '{}'::jsonb) from public.profiles
  on conflict (id) do nothing;
alter table public.profiles disable trigger user;
update public.profiles set zip = null, lat = null, lng = null, her = her - 'limits', him = him - 'limits';
alter table public.profiles enable trigger user;

-- Safety net: anything private sent to the profile (an old open page) is moved out before it is saved
create or replace function public.profiles_keep_private()
returns trigger language plpgsql security definer set search_path = public as $$
declare lim jsonb := new.her -> 'limits';
begin
  if new.zip is not null or new.lat is not null or new.lng is not null or lim is not null then
    insert into public.member_private as mp (id, zip, lat, lng, limits)
      values (new.id, new.zip, new.lat, new.lng, coalesce(lim, '{}'::jsonb))
    on conflict (id) do update set zip = coalesce(excluded.zip, mp.zip), lat = coalesce(excluded.lat, mp.lat),
      lng = coalesce(excluded.lng, mp.lng), limits = case when lim is null then mp.limits else excluded.limits end;
  end if;
  new.zip := null; new.lat := null; new.lng := null;
  new.her := new.her - 'limits'; new.him := new.him - 'limits';
  return new;
end $$;
drop trigger if exists profiles_keep_private on public.profiles;
create trigger profiles_keep_private before insert or update on public.profiles
  for each row execute function public.profiles_keep_private();

create or replace function public.near_me(lim int default 12)
returns table (id uuid, miles int) language sql stable security definer set search_path = public as $$
  select p.id, public.miles_between(m.lat, m.lng, o.lat, o.lng)
  from public.member_private m, public.profiles p join public.member_private o on o.id = p.id
  where m.id = auth.uid() and m.lat is not null and o.lat is not null and public.visible_member(p)
  order by p.discreet asc, 2 asc, p.updated_at desc limit least(lim, 50);
$$;

-- Distance, online and counts: only for yourself and members you are allowed to see (never blocked or hidden ones)
create or replace function public.card_stats(ids uuid[])
returns table (id uuid, photos int, views int, friends int, vals int, miles int, online boolean)
language sql stable security definer set search_path = public as $$
  select x.id,
    (select count(*)::int from public.profile_photos ph where ph.user_id = x.id and not ph.is_private and ph.review = 'ok'),
    (select coalesce(sum(v.views), 0)::int from public.profile_views v where v.viewed_id = x.id),
    (select count(*)::int from public.friendships f where f.status = 'accepted' and (f.requester_id = x.id or f.addressee_id = x.id)),
    (select count(*)::int from public.validations va where va.about_id = x.id and va.status = 'published'),
    (select public.miles_between(m.lat, m.lng, o.lat, o.lng) from public.member_private m, public.member_private o where m.id = auth.uid() and o.id = x.id),
    exists (select 1 from public.member_presence pr where pr.user_id = x.id and pr.last_seen_at > now() - interval '5 minutes')
  from unnest(ids[1:200]) as x(id)
  where public.is_approved()
    and (x.id = auth.uid() or exists (select 1 from public.profiles p where p.id = x.id and public.visible_member(p)));
$$;

-- ZIP search uses only the first 3 digits (the wider area), so nobody's exact ZIP can be guessed
create or replace function public.members_in_zip_area(z text)
returns setof uuid language sql stable security definer set search_path = public as $$
  select p.id from public.profiles p join public.member_private o on o.id = p.id
  where z ~ '^\d{3}' and left(o.zip, 3) = left(z, 3) and public.visible_member(p);
$$;
revoke all on function public.members_in_zip_area(text) from public, anon;
grant execute on function public.members_in_zip_area(text) to authenticated;

-- ========== 2. The email list never reveals whether an email is already on it ==========
create or replace function public.waitlist_quiet()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.waitlist w where lower(w.email) = lower(new.email)) then return null; end if;
  return new;
end $$;
do $$ begin
  if to_regclass('public.waitlist') is not null then
    drop trigger if exists waitlist_quiet on public.waitlist;
    create trigger waitlist_quiet before insert on public.waitlist for each row execute function public.waitlist_quiet();
  end if;
end $$;

-- ========== 4. Photos, videos and flyers: nothing shows until it has passed ==========
-- Blocked members and hidden profiles: photos and videos are closed too
create or replace function public.can_see_photo(owner uuid, priv boolean)
returns boolean language sql stable security definer set search_path = public as $$
  select owner = auth.uid() or public.is_admin()
    or (public.is_approved() and not public.is_blocked(owner)
      and not exists (select 1 from public.profiles p where p.id = owner and p.hidden)
      and (not priv or exists (select 1 from public.album_access a where a.owner_id = owner and a.viewer_id = auth.uid())));
$$;

create or replace function public.photo_review_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_untrusted() then
    if tg_op = 'INSERT' then new.review := 'pending'; new.review_notes := null; return new; end if;
    if new.path is distinct from old.path or new.user_id is distinct from old.user_id then raise exception 'not allowed'; end if;
    new.review := old.review; new.review_notes := old.review_notes;
    -- Moving a photo from the private album to public means it is checked again (faces must show)
    if old.is_private and not new.is_private and old.review = 'ok' then new.review := 'pending'; end if;
  end if;
  return new;
end $$;

drop policy if exists "add own photos" on public.profile_photos;
create policy "add own photos" on public.profile_photos for insert
  with check (user_id = auth.uid() and public.is_approved() and path like auth.uid()::text || '/%');
drop policy if exists "see allowed photos" on public.profile_photos;
create policy "see allowed photos" on public.profile_photos for select
  using (public.can_see_photo(user_id, is_private) and (user_id = auth.uid() or public.is_admin() or review = 'ok'));
drop policy if exists "member photos read" on storage.objects;
create policy "member photos read" on storage.objects for select to authenticated
  using (bucket_id = 'member-photos' and exists (
    select 1 from public.profile_photos p where p.path = objects.name and public.can_see_photo(p.user_id, p.is_private)
      and (p.user_id = auth.uid() or public.is_admin() or p.review = 'ok')));
-- A file can't be swapped for another one after it passes
drop policy if exists "member photos upload" on storage.objects;
create policy "member photos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'member-photos' and (storage.foldername(objects.name))[1] = auth.uid()::text and public.is_approved()
    and not exists (select 1 from public.profile_photos p where p.path = objects.name));

-- Videos wait for the admin's OK. Every existing video goes back in line once.
alter table public.profile_videos alter column review set default 'pending';
alter table public.profile_videos disable trigger user;
update public.profile_videos set review = 'pending' where review = 'ok';
alter table public.profile_videos enable trigger user;
create or replace function public.video_review_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_untrusted() then
    if tg_op = 'INSERT' then new.review := 'pending'; return new; end if;
    if new.path is distinct from old.path or new.user_id is distinct from old.user_id then raise exception 'not allowed'; end if;
    if not (coalesce(current_setting('outpost.flagging', true), '') = '1' and new.review = 'flagged') then new.review := old.review; end if;
  end if;
  return new;
end $$;
drop policy if exists "add own videos" on public.profile_videos;
create policy "add own videos" on public.profile_videos for insert
  with check (user_id = auth.uid() and public.is_approved() and path like auth.uid()::text || '/%'
    and (select count(*) from public.profile_videos v where v.user_id = auth.uid()) < 10);
drop policy if exists "see allowed videos" on public.profile_videos;
create policy "see allowed videos" on public.profile_videos for select
  using (public.can_see_photo(user_id, is_private) and (user_id = auth.uid() or public.is_admin() or review = 'ok'));
drop policy if exists "member videos read" on storage.objects;
create policy "member videos read" on storage.objects for select to authenticated
  using (bucket_id = 'member-videos' and exists (
    select 1 from public.profile_videos v where v.path = objects.name and public.can_see_photo(v.user_id, v.is_private)
      and (v.user_id = auth.uid() or public.is_admin() or v.review = 'ok')));
drop policy if exists "member videos upload" on storage.objects;
create policy "member videos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'member-videos' and (storage.foldername(objects.name))[1] = auth.uid()::text and public.is_approved()
    and not exists (select 1 from public.profile_videos v where v.path = objects.name));

drop policy if exists "event flyers upload" on storage.objects;
create policy "event flyers upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'event-flyers' and (storage.foldername(objects.name))[1] = auth.uid()::text and public.is_approved()
    and not exists (select 1 from public.events e where e.flyer_path = objects.name));
drop policy if exists "post event" on public.events;
create policy "post event" on public.events for insert
  with check (host_id = auth.uid() and public.is_approved() and starts_at > now()
    and starts_at <= now() + interval '180 days' and ends_at - starts_at <= interval '3 days'
    and (flyer_path is null or flyer_path like auth.uid()::text || '/%'));

-- ========== 5. 21+ ==========
-- id_age_ok is set by our server from the birth date on the ID. If it says no, the member can't be approved.
alter table public.applications add column if not exists id_age_ok boolean;
create or replace function public.applications_21()
returns trigger language plpgsql security definer set search_path = public as $$
declare d text;
begin
  if tg_op = 'INSERT' then
    if public.is_untrusted() then
      new.id_age_ok := null;
      -- The age on a profile is the member's choice, but it can't be under 21. (Older open pages still send a birth date.)
      if new.answers ->> 'dob' is null and new.answers ->> 'age' is null then raise exception 'age required'; end if;
      foreach d in array array[new.answers ->> 'age', new.answers -> 'partner1' ->> 'age', new.answers -> 'partner2' ->> 'age'] loop
        if d is not null and d::numeric < 21 then raise exception 'under_21'; end if;
      end loop;
      foreach d in array array[new.answers ->> 'dob', new.answers -> 'partner1' ->> 'dob', new.answers -> 'partner2' ->> 'dob'] loop
        if d is not null and d::date > (current_date - interval '21 years')::date then raise exception 'under_21'; end if;
      end loop;
    end if;
  elsif public.is_untrusted() then
    new.id_age_ok := old.id_age_ok;
  end if;
  if new.status = 'approved' and new.id_age_ok is false and (tg_op = 'INSERT' or old.status is distinct from 'approved') then raise exception 'under_21'; end if;
  return new;
end $$;
drop trigger if exists applications_21 on public.applications;
create trigger applications_21 before insert or update on public.applications
  for each row execute function public.applications_21();

-- ========== 7. Friend requests: accepting is the only change allowed ==========
revoke update on public.friendships from anon, authenticated;
grant update (status) on public.friendships to authenticated;
drop policy if exists "accept friend request" on public.friendships;
create policy "accept friend request" on public.friendships for update
  using (addressee_id = auth.uid() and not public.is_blocked(requester_id))
  with check (addressee_id = auth.uid());

commit;
