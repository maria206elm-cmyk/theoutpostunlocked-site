-- Little Black Book listings: fuller partner info, photos, a tracked membership link and saved places.
-- phone, years, socials and contact_name are for the admin only. Clicks are counted per day, never by member.
begin;
alter table public.partners drop constraint if exists partners_kind_check;
alter table public.partners add constraint partners_kind_check check (kind in ('Resort', 'Club', 'On-premise club', 'Off-premise club', 'Party host', 'Restaurant or bar', 'Hotel or house', 'Travel', 'Other'));
alter table public.partners
  add column if not exists welcome text[] not null default '{}' check (welcome <@ array['Couples', 'Ladies', 'Gentlemen']),
  add column if not exists hours text check (char_length(hours) <= 160),
  add column if not exists cover text check (char_length(cover) <= 160),
  add column if not exists dress text check (char_length(dress) <= 160),
  add column if not exists inside text[] not null default '{}' check (inside <@ array['Dance floor', 'Full bar', 'BYOB', 'Food', 'Pool', 'Hot tub', 'Private rooms', 'Overnight rooms', 'Live music or shows', 'Themed nights', 'Outdoor space', 'Dressing room']),
  add column if not exists first_time text check (char_length(first_time) <= 300),
  add column if not exists address text check (char_length(address) <= 160),
  add column if not exists show_address boolean not null default false,
  add column if not exists join_url text check (join_url ~* '^https?://[^\s"''<>]+$' and char_length(join_url) <= 300),
  add column if not exists phone text check (char_length(phone) between 7 and 25),
  add column if not exists years text check (char_length(years) <= 40),
  add column if not exists socials text check (char_length(socials) <= 200),
  add column if not exists rev int not null default 0,          -- goes up with every save, so a check can't approve something it didn't read
  add column if not exists photo_adds int not null default 0;

create table if not exists public.partner_photos (
  id uuid primary key default gen_random_uuid(),
  partner_id uuid not null references public.partners(id) on delete cascade,
  path text not null unique,
  sort int not null default 0,
  review text not null default 'pending' check (review in ('pending', 'ok', 'flagged')),
  review_notes text,
  created_at timestamptz not null default now()
);
create index if not exists partner_photos_partner on public.partner_photos (partner_id, sort);
create table if not exists public.partner_clicks (
  partner_id uuid not null references public.partners(id) on delete cascade,
  day date not null default current_date,
  kind text not null check (kind in ('join', 'site')),
  n int not null default 0,
  primary key (partner_id, day, kind)
);
create table if not exists public.saved_partners (
  owner_id uuid not null references auth.users(id) on delete cascade,
  partner_id uuid not null references public.partners(id) on delete cascade,
  primary key (owner_id, partner_id)
);
do $$ declare t text; begin
  foreach t in array array['partner_photos', 'partner_clicks', 'saved_partners'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;

-- ---------- the partner's own page ----------
create or replace function public.partner_photo_list(p_partner uuid, p_all boolean)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', h.id, 'path', h.path, 'review', h.review, 'notes', h.review_notes) order by h.sort, h.created_at), '[]'::jsonb)
  from public.partner_photos h where h.partner_id = p_partner and (p_all or h.review = 'ok');
$$;
create or replace function public.partner_me()
returns jsonb language sql stable security definer set search_path = public as $$
  select (to_jsonb(p) - array['review_notes', 'trusted', 'rev', 'photo_adds']) || jsonb_build_object(
    'photos', public.partner_photo_list(p.id, true),
    'clicks', (select coalesce(jsonb_object_agg(c.kind, c.t), '{}'::jsonb) from (select k.kind, sum(k.n) t from public.partner_clicks k where k.partner_id = p.id and k.day > current_date - 30 group by k.kind) c),
    'saves', (select count(*) from public.saved_partners s where s.partner_id = p.id))
  from public.partners p where p.id = auth.uid();
$$;
drop function if exists public.partner_save(text, text, text, text, text, text, text, text);
create or replace function public.partner_save(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare o public.partners; n public.partners; me uuid := auth.uid();
  t text[] := array['name', 'kind', 'city', 'state', 'website', 'contact_name', 'about', 'perk', 'hours', 'cover', 'dress', 'first_time', 'address', 'join_url', 'phone', 'years', 'socials'];
  j jsonb;
begin
  if me is null or not exists (select 1 from auth.users u where u.id = me and u.email_confirmed_at is not null) then raise exception 'not_allowed'; end if;
  if exists (select 1 from public.applications a where a.id = me) then raise exception 'member_account'; end if;
  select * into o from public.partners x where x.id = me for update;
  if o.status in ('suspended', 'declined') then raise exception 'not_allowed'; end if;
  -- Only these fields are read; anything else that is sent in is ignored
  select jsonb_object_agg(k, nullif(btrim(p->>k), '')) into j from unnest(t) k;
  j := j || jsonb_build_object('welcome', case when jsonb_typeof(p->'welcome') = 'array' then p->'welcome' else '[]' end,
    'inside', case when jsonb_typeof(p->'inside') = 'array' then p->'inside' else '[]' end, 'show_address', coalesce((p->>'show_address')::boolean, false));
  n := jsonb_populate_record(null::public.partners, j);
  if cardinality(n.welcome) = 0 or n.hours is null or n.phone is null then raise exception 'missing'; end if;
  insert into public.partners as q (id, name, kind, city, state, website, contact_name, about, perk, welcome, hours, cover, dress, inside, first_time, address, show_address, join_url, phone, years, socials)
    values (me, n.name, n.kind, n.city, n.state, n.website, n.contact_name, n.about, n.perk, n.welcome, n.hours, n.cover, n.dress, n.inside, n.first_time, n.address, n.show_address, n.join_url, n.phone, n.years, n.socials)
  on conflict (id) do update set name = excluded.name, kind = excluded.kind, city = excluded.city, state = excluded.state, website = excluded.website,
    contact_name = excluded.contact_name, about = excluded.about, perk = excluded.perk, welcome = excluded.welcome, hours = excluded.hours, cover = excluded.cover,
    dress = excluded.dress, inside = excluded.inside, first_time = excluded.first_time, address = excluded.address, show_address = excluded.show_address,
    join_url = excluded.join_url, phone = excluded.phone, years = excluded.years, socials = excluded.socials, rev = q.rev + 1, review_notes = null,
    -- A new name or link has to earn trust again; any change in words members can see goes back through the check
    trusted = q.trusted and (q.name, q.website, q.join_url) is not distinct from (excluded.name, excluded.website, excluded.join_url),
    status = case when (q.name, q.website, q.join_url, q.about, q.perk, q.city, q.state, q.hours, q.cover, q.dress, q.first_time, q.address)
      is distinct from (excluded.name, excluded.website, excluded.join_url, excluded.about, excluded.perk, excluded.city, excluded.state, excluded.hours, excluded.cover, excluded.dress, excluded.first_time, excluded.address) then 'pending' else q.status end;
end $$;

-- ---------- photos: 3 at the top, the rest in the carousel, 12 in all ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('partner-photos', 'partner-photos', false, 10485760, array['image/jpeg']) on conflict (id) do nothing;
create or replace function public.partner_photo_taken(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partner_photos h where h.path = p_path);
$$;
create or replace function public.partner_photo_room()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partners p where p.id = auth.uid() and p.status in ('pending', 'approved') and p.photo_adds < 150)
    and (select count(*) from storage.objects o where o.bucket_id = 'partner-photos' and o.name like auth.uid()::text || '/%') < 16;
$$;
create or replace function public.partner_photo_ok(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partner_photos h join public.partners p on p.id = h.partner_id where h.path = p_path
    and (p.id = auth.uid() or public.is_admin() or (public.is_approved() and p.status = 'approved' and h.review = 'ok')));
$$;
create or replace function public.partner_photo_add(p_path text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  perform 1 from public.partners p where p.id = auth.uid() and p.status in ('pending', 'approved') and p.photo_adds < 150 for update;
  if not found or p_path is null or p_path not like auth.uid()::text || '/%' then raise exception 'not_allowed'; end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'partner-photos' and o.name = p_path) then raise exception 'not_allowed'; end if;
  if (select count(*) from public.partner_photos h where h.partner_id = auth.uid()) >= 12 then raise exception 'too_many'; end if;
  insert into public.partner_photos (partner_id, path, sort)
    select auth.uid(), p_path, coalesce(max(h.sort), 0) + 1 from public.partner_photos h where h.partner_id = auth.uid() returning id into v;
  update public.partners set photo_adds = photo_adds + 1 where id = auth.uid();
  return v;
end $$;
create or replace function public.partner_photo_first(p_id uuid)
returns void language sql security definer set search_path = public as $$
  update public.partner_photos h set sort = (select min(x.sort) - 1 from public.partner_photos x where x.partner_id = auth.uid()) where h.id = p_id and h.partner_id = auth.uid();
$$;
-- Takes a photo off the page and returns its file. A live page keeps at least 3.
create or replace function public.partner_photo_remove(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v text; r text; s text;
begin
  select p.status into s from public.partners p where p.id = auth.uid() for update;
  select h.review into r from public.partner_photos h where h.id = p_id and h.partner_id = auth.uid();
  if s = 'approved' and r = 'ok' and (select count(*) from public.partner_photos h where h.partner_id = auth.uid() and h.review = 'ok') <= 3 then raise exception 'min_photos'; end if;
  delete from public.partner_photos h where h.id = p_id and h.partner_id = auth.uid() returning h.path into v;
  return v;
end $$;
drop policy if exists "partner photos read" on storage.objects;
create policy "partner photos read" on storage.objects for select to authenticated
  using (bucket_id = 'partner-photos' and ((storage.foldername(objects.name))[1] = auth.uid()::text or public.partner_photo_ok(objects.name)));
drop policy if exists "partner photos upload" on storage.objects;
create policy "partner photos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'partner-photos' and (storage.foldername(objects.name))[1] = auth.uid()::text and public.partner_photo_room() and not public.partner_photo_taken(objects.name));
-- A file stays put while the page uses it, so it can't be swapped after passing the check
drop policy if exists "partner photos delete" on storage.objects;
create policy "partner photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'partner-photos' and ((storage.foldername(objects.name))[1] = auth.uid()::text or public.is_admin()) and not public.partner_photo_taken(objects.name));

-- ---------- what members see ----------
drop function if exists public.partner_list();
create function public.partner_list()
returns table (id uuid, name text, kind text, city text, state text, website text, join_url text, about text, perk text, welcome text[], hours text, cover text, dress text,
  inside text[], first_time text, address text, founding boolean, photos jsonb, upcoming int, saved boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.kind, p.city, p.state, p.website, p.join_url, p.about, p.perk, p.welcome, p.hours, p.cover, p.dress, p.inside, p.first_time,
    case when p.show_address then p.address end, p.free_until is not null, public.partner_photo_list(p.id, false),
    (select count(*)::int from public.events e where e.host_id = p.id and e.status = 'approved' and e.ends_at > now()),
    exists (select 1 from public.saved_partners s where s.owner_id = auth.uid() and s.partner_id = p.id)
  from public.partners p where p.status = 'approved' and (public.is_approved() or public.is_admin()) order by lower(p.name);
$$;
create or replace function public.partner_click(p_id uuid, p_kind text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_approved(), false) or not exists (select 1 from public.partners p where p.id = p_id and p.status = 'approved') then return; end if;
  insert into public.partner_clicks as c (partner_id, kind, n) values (p_id, p_kind, 1)
    on conflict (partner_id, day, kind) do update set n = c.n + 1;
end $$;
create or replace function public.partner_keep(p_id uuid, p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_approved(), false) then raise exception 'not_allowed'; end if;
  if p_on then insert into public.saved_partners (owner_id, partner_id) select auth.uid(), p.id from public.partners p where p.id = p_id and p.status = 'approved' on conflict do nothing;
  else delete from public.saved_partners s where s.owner_id = auth.uid() and s.partner_id = p_id; end if;
end $$;

-- ---------- admin ----------
drop function if exists public.partner_admin_list();
create function public.partner_admin_list()
returns table (id uuid, email text, name text, kind text, city text, state text, website text, join_url text, contact_name text, phone text, years text, socials text, about text, perk text,
  welcome text[], hours text, cover text, dress text, inside text[], first_time text, address text, show_address boolean, photos jsonb, clicks int,
  status text, free_until date, review_notes text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, p.name, p.kind, p.city, p.state, p.website, p.join_url, p.contact_name, p.phone, p.years, p.socials, p.about, p.perk,
    p.welcome, p.hours, p.cover, p.dress, p.inside, p.first_time, p.address, p.show_address, public.partner_photo_list(p.id, true),
    (select coalesce(sum(c.n), 0)::int from public.partner_clicks c where c.partner_id = p.id), p.status, p.free_until, p.review_notes, p.created_at
  from public.partners p join auth.users u on u.id = p.id where public.is_admin() order by (p.status = 'pending') desc, p.created_at desc;
$$;
create or replace function public.partner_photo_review(p_id uuid, p_ok boolean)
returns text language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'not_allowed'; end if;
  if p_ok then update public.partner_photos set review = 'ok', review_notes = null where id = p_id; return null; end if;
  delete from public.partner_photos where id = p_id returning path into v;
  return v;
end $$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'partner\_%' loop
    execute 'revoke all on function ' || f || ' from public, anon';
    execute 'grant execute on function ' || f || ' to authenticated, service_role';
  end loop;
end $$;
-- Only other functions call this one: it would show any partner's unchecked photos
revoke all on function public.partner_photo_list(uuid, boolean) from authenticated;
commit;
