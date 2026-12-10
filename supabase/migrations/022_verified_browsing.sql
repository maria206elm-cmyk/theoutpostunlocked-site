-- Members see other members only when their own profile is complete AND they have their 2 verified profile photos.
-- Only those 2 are compared with the ID; any other photo just needs the normal photo check.
-- Run after 021. Publish the matching page + check-member-photo changes right after.
begin;

-- The 2 verified profile photos. Only our server or the admin can set these.
alter table public.profile_photos add column if not exists is_profile boolean not null default false;
alter table public.profile_photos add column if not exists shows_both boolean not null default false;   -- couples: both partners' faces show
alter table public.profile_photos add column if not exists replace_id uuid;   -- which verified photo this one is meant to replace
create or replace function public.photo_review_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_untrusted() then
    if tg_op = 'INSERT' then new.review := 'pending'; new.review_notes := null; new.is_profile := false; new.shows_both := false; new.replace_id := null; return new; end if;
    if new.path is distinct from old.path or new.user_id is distinct from old.user_id then raise exception 'not allowed'; end if;
    new.review := old.review; new.review_notes := old.review_notes; new.is_profile := old.is_profile; new.shows_both := old.shows_both; new.replace_id := old.replace_id;
    -- Moving a photo from the private album to public means it is checked again (faces must show)
    if old.is_private and not new.is_private and old.review = 'ok' then new.review := 'pending'; end if;
  end if;
  return new;
end $$;

-- Make a photo one of the 2 verified profile photos; the one it replaces becomes an ordinary photo.
create or replace function public.approve_profile(photo uuid, replaces uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid;
begin
  if public.is_untrusted() then raise exception 'not allowed'; end if;
  update public.profile_photos set review = 'ok', is_profile = true, is_private = false,
    review_notes = case when review_notes = 'Profile photo match' then review_notes end
    where id = photo returning user_id into uid;
  if (select count(*) from public.profile_photos where user_id = uid and is_profile) > 2 then
    update public.profile_photos set is_profile = false where id = (
      select id from public.profile_photos where user_id = uid and is_profile and id <> photo
      order by (id = replaces) desc nulls last, created_at limit 1);
  end if;
  update public.profile_photos set replace_id = null where id = photo;
end $$;
revoke all on function public.approve_profile(uuid, uuid) from public, anon;
grant execute on function public.approve_profile(uuid, uuid) to authenticated, service_role;

create or replace function public.age_ok(a text)
returns boolean language sql immutable as $$ select coalesce(a ~ '^[2-9][0-9]$' and a::int >= 21, false) $$;

create or replace function public.answers_complete(p public.profiles)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(char_length(btrim(p.about)) > 0, false)
    and cardinality(p.looking_for) > 0 and cardinality(p.connection) > 0
    and (coalesce(p.city, '') <> '' or exists (select 1 from public.member_private m where m.id = p.id and m.zip is not null))
    and not exists (select 1 from unnest(array['play', 'host', 'times']) k
      where jsonb_typeof(p.her -> k) is distinct from 'array' or p.her -> k = '[]'::jsonb)
    and not exists (select 1 from unnest(array['Kissing', 'Same room', 'Separate room', 'Full swap', 'Girl/girl', 'Guy/guy',
      'More than 2 couples', 'Overnight stays', 'Photos or video', 'Watching only']) l
      where coalesce(p.her -> 'lims' ->> l, '') not in ('yes', 'soft', 'hard'))
    and public.age_ok(p.her ->> 'age') and (not p.is_couple or public.age_ok(p.him ->> 'age'))
    and not exists (select 1 from unnest(array['height', 'body', 'ethnicity', 'smoking', 'drinking', 'sexuality', 'orientation',
      'experience', 'looks', 'mind', 'pace', 'kiss', 'protect', 'f420', 'role', 'lang']) k
      where coalesce(p.her ->> k, '') = '' or (p.is_couple and coalesce(p.him ->> k, '') = ''));
$$;

-- "completed" is decided here, never by the browser. (Runs after the other profile triggers: names sort alphabetically.)
create or replace function public.profiles_completed()
returns trigger language plpgsql security definer set search_path = public as $$
begin new.completed := public.answers_complete(new); return new; end $$;
drop trigger if exists profiles_zcompleted on public.profiles;
create trigger profiles_zcompleted before insert or update on public.profiles
  for each row execute function public.profiles_completed();
update public.profiles p set completed = public.answers_complete(p)
  where exists (select 1 from public.applications a where a.id = p.id and a.username is not null);

create or replace function public.ok_photos(uid uuid)
returns int language sql stable security definer set search_path = public as $$
  select count(*)::int from public.profile_photos where user_id = uid and is_profile and not is_private and review = 'ok';
$$;
-- An approved member whose own profile is finished and whose photos are verified
create or replace function public.can_browse()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_approved() and exists (select 1 from public.profiles p where p.id = auth.uid() and p.completed)
    and public.ok_photos(auth.uid()) >= 2;
$$;

drop policy if exists "approved members see completed profiles" on public.profiles;
create policy "approved members see completed profiles" on public.profiles for select
  using (id = auth.uid() or public.is_admin()
    or (public.can_browse() and completed and not hidden and not public.is_blocked(id) and public.ok_photos(id) >= 2));
create or replace function public.visible_member(p public.profiles)
returns boolean language sql stable security definer set search_path = public as $$
  select public.can_browse() and p.id <> auth.uid() and p.completed and not p.hidden and not public.is_blocked(p.id) and public.ok_photos(p.id) >= 2;
$$;
create or replace function public.can_see_photo(owner uuid, priv boolean)
returns boolean language sql stable security definer set search_path = public as $$
  select owner = auth.uid() or public.is_admin()
    or (public.can_browse() and not public.is_blocked(owner)
      and not exists (select 1 from public.profiles p where p.id = owner and p.hidden)
      and (not priv or exists (select 1 from public.album_access a where a.owner_id = owner and a.viewer_id = auth.uid())));
$$;
create or replace function public.can_message(other uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.can_browse() and other <> auth.uid()
    and exists (select 1 from public.applications a where a.id = other and a.status = 'approved')
    and not public.is_blocked(other);
$$;
drop policy if exists "see live posts" on public.date_posts;
create policy "see live posts" on public.date_posts for select
  using (user_id = auth.uid() or public.is_admin()
    or (public.can_browse() and ends_at > now() and not public.is_blocked(user_id)));
drop policy if exists "see events" on public.events;
create policy "see events" on public.events for select
  using (host_id = auth.uid() or public.is_admin()
    or (public.can_browse() and status = 'approved' and ends_at > now() and not public.is_blocked(host_id)));

-- Swapping a verified photo: the old one stays until the new one is approved, so a member never drops below 2.
create or replace function public.keep_verified_photos()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_untrusted() and old.is_profile and not old.is_private and old.review = 'ok' and public.ok_photos(old.user_id) <= 2
     and (tg_op = 'DELETE' or new.is_private) then
    raise exception 'keep_verified' using hint = 'Add your new photo first. Once it is approved, you can remove this one.';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;
drop trigger if exists keep_verified_photos on public.profile_photos;
create trigger keep_verified_photos before update or delete on public.profile_photos
  for each row execute function public.keep_verified_photos();
drop policy if exists "member photos delete" on storage.objects;
create policy "member photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'member-photos' and (storage.foldername(objects.name))[1] = auth.uid()::text
    and not exists (select 1 from public.profile_photos p where p.path = objects.name));

commit;
