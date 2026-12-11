-- Partners, round 2: new business types, day-by-day hours, page views, "Claim your treat",
-- member reviews (Kind words) that Mia approves first, and an Insights summary for each partner.
-- Views and claims are counted per day. A partner sees numbers, never which member did what.
begin;

-- ---------- what a partner can be ----------
alter table public.partners drop constraint if exists partners_kind_check;
alter table public.partners add constraint partners_kind_check check (kind in ('Resort', 'Club', 'On-premise club', 'Off-premise club', 'Party host',
  'Restaurant or bar', 'Hotel or house', 'Hotel', 'House rental', 'Event space', 'Travel', 'Travel agent', 'Plastic surgery or med spa', 'Other'));
alter table public.partners drop constraint if exists partners_inside_check;
alter table public.partners add constraint partners_inside_check check (inside <@ array['Dance floor', 'Full bar', 'BYOB', 'Food', 'Dining', 'Pool', 'Hot tub',
  'Private rooms', 'Overnight rooms', 'Live music or shows', 'Themed nights', 'Outdoor space', 'Dressing room', 'Private party space']);
-- Hours are now written out day by day, with room for a lunch and a dinner window
alter table public.partners drop constraint if exists partners_hours_check;
alter table public.partners add constraint partners_hours_check check (char_length(hours) <= 600);
alter table public.partners add column if not exists hours_week jsonb;

-- ---------- page views and treat claims, counted per day ----------
alter table public.partner_clicks drop constraint if exists partner_clicks_kind_check;
alter table public.partner_clicks add constraint partner_clicks_kind_check check (kind in ('join', 'site', 'view', 'treat'));

create or replace function public.partner_click(p_id uuid, p_kind text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if p_kind not in ('join', 'site', 'view') then return; end if;
  if not coalesce(public.is_approved(), false) or not exists (select 1 from public.partners p where p.id = p_id and p.status = 'approved') then return; end if;
  insert into public.partner_clicks as c (partner_id, kind, n) values (p_id, p_kind, 1)
    on conflict (partner_id, day, kind) do update set n = c.n + 1;
end $$;

-- A member claims a partner's treat and gets a code to show at the door. Counted once per member per partner per day.
create table if not exists public.partner_treats (
  partner_id uuid not null references public.partners(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  day date not null default current_date,
  primary key (partner_id, user_id, day)
);
alter table public.partner_treats enable row level security;
revoke all on public.partner_treats from anon, authenticated;
grant all on public.partner_treats to service_role;

create or replace function public.partner_treat_claim(p_id uuid)
returns text language plpgsql security definer set search_path = public as $$
declare no bigint;
begin
  if not coalesce(public.is_approved(), false) then raise exception 'not_allowed'; end if;
  if not exists (select 1 from public.partners p where p.id = p_id and p.status = 'approved' and p.perk is not null) then raise exception 'not_allowed'; end if;
  insert into public.partner_treats (partner_id, user_id) values (p_id, auth.uid()) on conflict do nothing;
  if found then
    insert into public.partner_clicks as c (partner_id, kind, n) values (p_id, 'treat', 1)
      on conflict (partner_id, day, kind) do update set n = c.n + 1;
  end if;
  select a.member_no into no from public.applications a where a.id = auth.uid();
  return 'OUTPOST-' || coalesce(no::text, upper(left(replace(auth.uid()::text, '-', ''), 6)));
end $$;

-- ---------- Kind words: member reviews, shown only after Mia approves ----------
create table if not exists public.partner_reviews (
  id uuid primary key default gen_random_uuid(),
  partner_id uuid not null references public.partners(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (char_length(body) between 10 and 500),
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined')),
  created_at timestamptz not null default now(),
  unique (partner_id, user_id)
);
alter table public.partner_reviews enable row level security;
revoke all on public.partner_reviews from anon, authenticated;
grant all on public.partner_reviews to service_role;

-- One review per member per place; writing again replaces it and sends it back for approval
create or replace function public.partner_review_write(p_id uuid, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.can_browse(), false) then raise exception 'not_allowed'; end if;
  if not exists (select 1 from public.partners p where p.id = p_id and p.status = 'approved') then raise exception 'not_allowed'; end if;
  insert into public.partner_reviews as r (partner_id, user_id, body) values (p_id, auth.uid(), btrim(p_body))
    on conflict (partner_id, user_id) do update set body = excluded.body, status = 'pending', created_at = now();
end $$;

-- Approved reviews, plus the viewer's own (with its status), from members the viewer may see
create or replace function public.partner_reviews_list(p_id uuid)
returns table (id uuid, user_id uuid, body text, status text, created_at timestamptz, mine boolean)
language sql stable security definer set search_path = public as $$
  select r.id, r.user_id, r.body, r.status, r.created_at, r.user_id = auth.uid()
  from public.partner_reviews r join public.profiles f on f.id = r.user_id
  where r.partner_id = p_id and public.can_browse()
    and ((r.status = 'approved' and public.visible_member(f)) or r.user_id = auth.uid())
  order by r.created_at desc limit 100;
$$;

create or replace function public.partner_review_admin_list()
returns table (id uuid, partner_id uuid, partner_name text, user_id uuid, username text, body text, status text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, r.partner_id, p.name, r.user_id, f.username, r.body, r.status, r.created_at
  from public.partner_reviews r join public.partners p on p.id = r.partner_id left join public.profiles f on f.id = r.user_id
  where public.is_admin() order by (r.status = 'pending') desc, r.created_at desc limit 300;
$$;

create or replace function public.partner_review_set(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() or p_status not in ('approved', 'declined') then raise exception 'not_allowed'; end if;
  update public.partner_reviews set status = p_status where id = p_id;
end $$;

-- ---------- the partner's own numbers ----------
create or replace function public.partner_insights(p_days int)
returns jsonb language sql stable security definer set search_path = public as $$
  with d as (select greatest(1, least(coalesce(p_days, 30), 365)) n)
  select jsonb_build_object(
    'days', (select n from d),
    'counts', (select coalesce(jsonb_object_agg(c.kind, c.t), '{}'::jsonb) from (select k.kind, sum(k.n) t from public.partner_clicks k, d
       where k.partner_id = auth.uid() and k.day > current_date - d.n group by k.kind) c),
    'before', (select coalesce(sum(k.n), 0) from public.partner_clicks k, d
       where k.partner_id = auth.uid() and k.kind = 'view' and k.day <= current_date - d.n and k.day > current_date - 2 * d.n),
    'likes', (select count(*) from public.partner_likes l where l.partner_id = auth.uid()),
    'saves', (select count(*) from public.saved_partners s where s.partner_id = auth.uid()),
    'reviews', (select count(*) from public.partner_reviews r where r.partner_id = auth.uid() and r.status = 'approved'),
    'latest', (select jsonb_agg(x) from (select r.body, r.created_at from public.partner_reviews r
       where r.partner_id = auth.uid() and r.status = 'approved' order by r.created_at desc limit 3) x))
  where public.is_partner();
$$;

-- ---------- saving: "Who's welcome" is gone, hours come day by day ----------
create or replace function public.partner_save(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare o public.partners; n public.partners; me uuid := auth.uid();
  t text[] := array['name', 'kind', 'city', 'state', 'website', 'contact_name', 'about', 'perk', 'hours', 'cover', 'dress', 'first_time', 'address', 'join_url', 'phone', 'years', 'socials', 'legal_name'];
  j jsonb;
begin
  if me is null or not exists (select 1 from auth.users u where u.id = me and u.email_confirmed_at is not null) then raise exception 'not_allowed'; end if;
  if exists (select 1 from public.applications a where a.id = me) then raise exception 'member_account'; end if;
  select * into o from public.partners x where x.id = me for update;
  if o.status in ('suspended', 'declined') then raise exception 'not_allowed'; end if;
  -- Only these fields are read; anything else that is sent in is ignored
  select jsonb_object_agg(k, nullif(btrim(p->>k), '')) into j from unnest(t) k;
  j := j || jsonb_build_object('welcome', '[]'::jsonb,
    'inside', case when jsonb_typeof(p->'inside') = 'array' then p->'inside' else '[]' end, 'show_address', coalesce((p->>'show_address')::boolean, false),
    'hours_week', case when jsonb_typeof(p->'hours_week') = 'array' and jsonb_array_length(p->'hours_week') = 7 then p->'hours_week' end);
  n := jsonb_populate_record(null::public.partners, j);
  if n.hours is null or n.phone is null or n.legal_name is null then raise exception 'missing'; end if;
  insert into public.partners as q (id, name, kind, city, state, website, contact_name, about, perk, welcome, hours, hours_week, cover, dress, inside, first_time, address, show_address, join_url, phone, years, socials, legal_name)
    values (me, n.name, n.kind, n.city, n.state, n.website, n.contact_name, n.about, n.perk, n.welcome, n.hours, n.hours_week, n.cover, n.dress, n.inside, n.first_time, n.address, n.show_address, n.join_url, n.phone, n.years, n.socials, n.legal_name)
  on conflict (id) do update set name = excluded.name, kind = excluded.kind, city = excluded.city, state = excluded.state, website = excluded.website,
    contact_name = excluded.contact_name, about = excluded.about, perk = excluded.perk, welcome = excluded.welcome, hours = excluded.hours, hours_week = excluded.hours_week, cover = excluded.cover,
    dress = excluded.dress, inside = excluded.inside, first_time = excluded.first_time, address = excluded.address, show_address = excluded.show_address,
    join_url = excluded.join_url, phone = excluded.phone, years = excluded.years, socials = excluded.socials, legal_name = excluded.legal_name, rev = q.rev + 1, review_notes = null,
    trusted = q.trusted and (q.name, q.website, q.join_url) is not distinct from (excluded.name, excluded.website, excluded.join_url),
    status = case when (q.name, q.website, q.join_url, q.about, q.perk, q.city, q.state, q.hours, q.cover, q.dress, q.first_time, q.address)
      is distinct from (excluded.name, excluded.website, excluded.join_url, excluded.about, excluded.perk, excluded.city, excluded.state, excluded.hours, excluded.cover, excluded.dress, excluded.first_time, excluded.address) then 'pending' else q.status end;
end $$;

do $$ declare f text; begin
  foreach f in array array['partner_click(uuid, text)', 'partner_treat_claim(uuid)', 'partner_review_write(uuid, text)', 'partner_reviews_list(uuid)',
    'partner_review_admin_list()', 'partner_review_set(uuid, text)', 'partner_insights(integer)', 'partner_save(jsonb)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated, service_role';
  end loop;
end $$;
commit;
