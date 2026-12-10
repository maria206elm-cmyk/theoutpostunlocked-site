-- Members' feed: posts, polls, trips, comments and key reactions.
-- Hidden until opened: only the admin and people listed in feed_preview can use it. To open it to every verified member:
--   update public.feed_settings set is_open = true;
-- Members never touch these tables directly; everything goes through the functions below.
begin;

create table if not exists public.feed_settings (only_row boolean primary key default true check (only_row), is_open boolean not null default false);
insert into public.feed_settings default values on conflict do nothing;
create table if not exists public.feed_preview (user_id uuid primary key references auth.users(id) on delete cascade);

create table if not exists public.feed_posts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('post', 'poll', 'trip')),
  body text not null default '' check (char_length(body) <= 600),
  options text[] not null default '{}',
  trip_city text, trip_from date, trip_to date,
  photo_path text unique,
  audience text not null default 'all' check (audience in ('all', 'friends')),
  review text not null default 'pending' check (review in ('pending', 'ok', 'flagged')),
  review_notes text,
  created_at timestamptz not null default now()
);
create index if not exists feed_posts_new_idx on public.feed_posts (created_at desc);
create index if not exists feed_posts_user_idx on public.feed_posts (user_id, created_at desc);
create table if not exists public.feed_comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.feed_posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 400),
  review text not null default 'pending' check (review in ('pending', 'ok', 'flagged')),
  review_notes text,
  created_at timestamptz not null default now()
);
create index if not exists feed_comments_post_idx on public.feed_comments (post_id, created_at);
create table if not exists public.feed_keys (
  post_id uuid not null references public.feed_posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (post_id, user_id)
);
create table if not exists public.feed_votes (
  post_id uuid not null references public.feed_posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  choice int not null,
  primary key (post_id, user_id)
);
do $$ declare t text; begin
  foreach t in array array['feed_settings', 'feed_preview', 'feed_posts', 'feed_comments', 'feed_keys', 'feed_votes'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;

-- ---------- who may use it ----------
create or replace function public.feed_ok()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.is_admin(), false)
    or (public.is_approved() and exists (select 1 from public.feed_preview v where v.user_id = auth.uid()))
    or ((select is_open from public.feed_settings) and public.can_browse());
$$;
create or replace function public.feed_friends(other uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.friendships f where f.status = 'accepted'
    and ((f.requester_id = auth.uid() and f.addressee_id = other) or (f.requester_id = other and f.addressee_id = auth.uid())));
$$;
-- Someone this member may see at all: not blocked (either way), not hidden, still approved
create or replace function public.feed_author_ok(other uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select other = auth.uid() or public.is_admin()
    or (not public.is_blocked(other)
      and exists (select 1 from public.applications a where a.id = other and a.status = 'approved')
      and exists (select 1 from public.profiles p where p.id = other and not p.hidden));
$$;
create or replace function public.feed_can_see(p public.feed_posts)
returns boolean language sql stable security definer set search_path = public as $$
  select public.feed_ok() and (p.user_id = auth.uid() or public.is_admin()
    or (p.review = 'ok' and public.feed_author_ok(p.user_id) and (p.audience = 'all' or public.feed_friends(p.user_id))));
$$;

-- ---------- reading ----------
create or replace function public.feed_list(p_scope text default 'all', p_before timestamptz default null, p_lim int default 20)
returns table (id uuid, user_id uuid, username text, is_couple boolean, city text, mine boolean, kind text, body text, options text[],
  votes int[], my_vote int, trip_city text, trip_from date, trip_to date, photo_path text, audience text, review text, review_notes text,
  key_count int, my_key boolean, comment_count int, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, p.user_id, m.username, m.is_couple, m.city, p.user_id = auth.uid(), p.kind, p.body, p.options,
    case when p.kind = 'poll' then array(select (select count(*)::int from public.feed_votes v where v.post_id = p.id and v.choice = i)
      from generate_series(1, cardinality(p.options)) i order by i) end,
    (select v.choice from public.feed_votes v where v.post_id = p.id and v.user_id = auth.uid()),
    p.trip_city, p.trip_from, p.trip_to, p.photo_path, p.audience, p.review,
    case when p.user_id = auth.uid() then p.review_notes end,
    (select count(*)::int from public.feed_keys k where k.post_id = p.id),
    exists (select 1 from public.feed_keys k where k.post_id = p.id and k.user_id = auth.uid()),
    (select count(*)::int from public.feed_comments c where c.post_id = p.id and c.review = 'ok' and public.feed_author_ok(c.user_id)),
    p.created_at
  from public.feed_posts p join public.profiles m on m.id = p.user_id
  where public.feed_can_see(p)
    and (p.review = 'ok' or p.user_id = auth.uid())
    and (p_before is null or p.created_at < p_before)
    and (p.kind <> 'trip' or p.trip_to >= current_date)
    and (p_scope <> 'friends' or p.user_id = auth.uid() or public.feed_friends(p.user_id))
    and (p_scope <> 'near' or p.user_id = auth.uid() or coalesce((select public.miles_between(a.lat, a.lng, b.lat, b.lng)
      from public.member_private a, public.member_private b where a.id = auth.uid() and b.id = p.user_id), 99999) <= 60)
  order by p.created_at desc limit least(greatest(p_lim, 1), 50);
$$;
create or replace function public.feed_comment_list(p_post uuid)
returns table (id uuid, user_id uuid, username text, body text, mine boolean, can_delete boolean, review text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select c.id, c.user_id, m.username, c.body, c.user_id = auth.uid(),
    c.user_id = auth.uid() or p.user_id = auth.uid() or public.is_admin(), c.review, c.created_at
  from public.feed_comments c join public.feed_posts p on p.id = c.post_id join public.profiles m on m.id = c.user_id
  where c.post_id = p_post and public.feed_can_see(p)
    and (c.user_id = auth.uid() or (c.review = 'ok' and public.feed_author_ok(c.user_id)))
  order by c.created_at limit 200;
$$;

-- ---------- writing ----------
create or replace function public.feed_post(p_kind text, p_body text, p_options text[] default '{}', p_trip_city text default null,
  p_from date default null, p_to date default null, p_photo text default null, p_audience text default 'all')
returns uuid language plpgsql security definer set search_path = public as $$
declare new_id uuid; opts text[] := '{}'; o text; b text := btrim(coalesce(p_body, '')); c text := nullif(btrim(coalesce(p_trip_city, '')), '');
begin
  if not public.feed_ok() or not public.is_approved() then raise exception 'not_allowed'; end if;
  perform pg_advisory_xact_lock(hashtext('feed:' || auth.uid()::text));
  if (select count(*) from public.feed_posts f where f.user_id = auth.uid() and f.created_at > now() - interval '24 hours') >= 3 then raise exception 'feed_limit'; end if;
  foreach o in array coalesce(p_options, '{}') loop
    if btrim(o) <> '' then opts := opts || left(btrim(o), 60); end if;
  end loop;
  if p_kind = 'poll' and (b = '' or cardinality(opts) not between 2 and 4) then raise exception 'poll_needs'; end if;
  if p_kind = 'trip' and (c is null or char_length(c) > 60 or p_from is null or p_to is null or p_to < p_from or p_to < current_date
    or p_from > current_date + 365 or p_to - p_from > 60) then raise exception 'trip_needs'; end if;
  if p_kind = 'post' and b = '' and p_photo is null then raise exception 'empty'; end if;
  if public.contains_contact(b) or public.contains_contact(c) or exists (select 1 from unnest(opts) x where public.contains_contact(x)) then raise exception 'contact_details'; end if;
  if p_photo is not null and p_photo not like auth.uid()::text || '/%' then raise exception 'not_allowed'; end if;
  insert into public.feed_posts (user_id, kind, body, options, trip_city, trip_from, trip_to, photo_path, audience)
    values (auth.uid(), p_kind, b, case when p_kind = 'poll' then opts else '{}' end,
      case when p_kind = 'trip' then c end, case when p_kind = 'trip' then p_from end, case when p_kind = 'trip' then p_to end,
      case when p_kind = 'post' then p_photo end, case when p_audience = 'friends' then 'friends' else 'all' end)
    returning id into new_id;
  return new_id;
end $$;
create or replace function public.feed_delete(p_post uuid)
returns text language plpgsql security definer set search_path = public as $$
declare ph text;
begin
  delete from public.feed_posts where id = p_post and (user_id = auth.uid() or public.is_admin()) returning photo_path into ph;
  return ph;
end $$;
create or replace function public.feed_key(p_post uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.feed_posts p where p.id = p_post and p.review = 'ok' and public.feed_can_see(p)) then raise exception 'not_allowed'; end if;
  delete from public.feed_keys where post_id = p_post and user_id = auth.uid();
  if found then return false; end if;
  insert into public.feed_keys values (p_post, auth.uid());
  return true;
end $$;
create or replace function public.feed_vote(p_post uuid, p_choice int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.feed_posts p where p.id = p_post and p.kind = 'poll' and p.review = 'ok'
    and p_choice between 1 and cardinality(p.options) and public.feed_can_see(p)) then raise exception 'not_allowed'; end if;
  insert into public.feed_votes values (p_post, auth.uid(), p_choice) on conflict (post_id, user_id) do update set choice = excluded.choice;
end $$;
create or replace function public.feed_comment(p_post uuid, p_body text)
returns uuid language plpgsql security definer set search_path = public as $$
declare new_id uuid; b text := btrim(coalesce(p_body, ''));
begin
  if not public.is_approved() or not exists (select 1 from public.feed_posts p where p.id = p_post and p.review = 'ok' and public.feed_can_see(p)) then raise exception 'not_allowed'; end if;
  perform pg_advisory_xact_lock(hashtext('feed:' || auth.uid()::text));
  if (select count(*) from public.feed_comments c where c.user_id = auth.uid() and c.created_at > now() - interval '24 hours') >= 50 then raise exception 'feed_limit'; end if;
  if public.contains_contact(b) then raise exception 'contact_details'; end if;
  insert into public.feed_comments (post_id, user_id, body) values (p_post, auth.uid(), b) returning id into new_id;
  return new_id;
end $$;
create or replace function public.feed_comment_delete(p_comment uuid)
returns void language sql security definer set search_path = public as $$
  delete from public.feed_comments c using public.feed_posts p
    where c.id = p_comment and p.id = c.post_id and (c.user_id = auth.uid() or p.user_id = auth.uid() or public.is_admin());
$$;
-- A report hides it until the admin looks
create or replace function public.feed_report(p_post uuid default null, p_comment uuid default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_post is not null then
    update public.feed_posts p set review = 'flagged', review_notes = 'Reported by a member'
      where p.id = p_post and p.review = 'ok' and p.user_id <> auth.uid() and public.feed_can_see(p);
  else
    update public.feed_comments c set review = 'flagged', review_notes = 'Reported by a member' from public.feed_posts p
      where c.id = p_comment and p.id = c.post_id and c.review = 'ok' and c.user_id <> auth.uid() and public.feed_can_see(p);
  end if;
end $$;

-- ---------- admin ----------
create or replace function public.feed_review_list()
returns table (what text, id uuid, username text, body text, options text[], photo_path text, review text, review_notes text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select x.* from (
    select 'post'::text, p.id, m.username, concat_ws(' ', nullif(p.body, ''), p.trip_city), p.options, p.photo_path, p.review, p.review_notes, p.created_at
      from public.feed_posts p left join public.profiles m on m.id = p.user_id where p.review <> 'ok'
    union all
    select 'comment', c.id, m.username, c.body, '{}'::text[], null, c.review, c.review_notes, c.created_at
      from public.feed_comments c left join public.profiles m on m.id = c.user_id where c.review <> 'ok') x
  where public.is_admin() order by 9 desc limit 200;
$$;
create or replace function public.feed_review_ok(p_what text, p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'not_allowed'; end if;
  if p_what = 'post' then update public.feed_posts set review = 'ok', review_notes = null where id = p_id;
  else update public.feed_comments set review = 'ok', review_notes = null where id = p_id; end if;
end $$;

-- ---------- photos ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('feed-photos', 'feed-photos', false, 10485760, array['image/jpeg']) on conflict (id) do nothing;
create or replace function public.feed_photo_ok(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.feed_posts p where p.photo_path = p_path and public.feed_can_see(p));
$$;
create or replace function public.feed_photo_taken(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.feed_posts p where p.photo_path = p_path);
$$;
drop policy if exists "feed photos read" on storage.objects;
create policy "feed photos read" on storage.objects for select to authenticated
  using (bucket_id = 'feed-photos' and public.feed_photo_ok(objects.name));
drop policy if exists "feed photos upload" on storage.objects;
create policy "feed photos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'feed-photos' and (storage.foldername(objects.name))[1] = auth.uid()::text and public.feed_ok()
    and not public.feed_photo_taken(objects.name));
-- A file stays put while a post uses it, so it can't be swapped after passing the check
drop policy if exists "feed photos delete" on storage.objects;
create policy "feed photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'feed-photos' and ((storage.foldername(objects.name))[1] = auth.uid()::text or public.is_admin())
    and not public.feed_photo_taken(objects.name));

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'feed\_%' loop
    execute 'revoke all on function ' || f || ' from public, anon';
    execute 'grant execute on function ' || f || ' to authenticated, service_role';
  end loop;
end $$;
commit;
