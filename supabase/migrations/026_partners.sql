-- Partners: clubs, resorts and party hosts with their own login. They post events and see counts only, never members.
begin;
create table if not exists public.partners (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 2 and 80),
  kind text not null check (kind in ('Resort', 'Club', 'Party host', 'Restaurant or bar', 'Hotel or house', 'Travel', 'Other')),
  city text not null check (char_length(city) between 2 and 60),
  state text not null check (char_length(state) between 2 and 40),
  website text check (website is null or (website ~* '^https?://[^\s"''<>]+$' and char_length(website) <= 200)),
  contact_name text not null check (char_length(contact_name) between 2 and 80),
  about text not null check (char_length(about) between 20 and 600),
  perk text check (perk is null or char_length(perk) <= 160),
  status text not null default 'pending' check (status in ('pending', 'approved', 'suspended', 'declined')),
  free_until date,
  created_at timestamptz not null default now()
);
alter table public.partners enable row level security;
revoke all on public.partners from anon, authenticated;
grant all on public.partners to service_role;

create or replace function public.is_partner()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.partners p where p.id = auth.uid() and p.status = 'approved');
$$;
create or replace function public.partner_can_post()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_partner() and (select count(*) from public.events e where e.host_id = auth.uid() and e.ends_at > now()) < 60;
$$;
-- Anyone who isn't a partner, or a partner in good standing
create or replace function public.host_ok(host uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.partners p where p.id = host and p.status <> 'approved');
$$;

create or replace function public.partner_me()
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(p) from public.partners p where p.id = auth.uid();
$$;
create or replace function public.partner_save(p_name text, p_kind text, p_city text, p_state text, p_website text, p_contact text, p_about text, p_perk text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from auth.users u where u.id = auth.uid() and u.email_confirmed_at is not null) then raise exception 'not_allowed'; end if;
  if exists (select 1 from public.applications a where a.id = auth.uid()) then raise exception 'member_account'; end if;
  if exists (select 1 from public.partners p where p.id = auth.uid() and p.status in ('suspended', 'declined')) then raise exception 'not_allowed'; end if;
  insert into public.partners as p (id, name, kind, city, state, website, contact_name, about, perk)
    values (auth.uid(), btrim(p_name), p_kind, btrim(p_city), btrim(p_state), nullif(btrim(p_website), ''), btrim(p_contact), btrim(p_about), nullif(btrim(p_perk), ''))
  on conflict (id) do update set name = excluded.name, kind = excluded.kind, city = excluded.city, state = excluded.state, website = excluded.website,
    contact_name = excluded.contact_name, about = excluded.about, perk = excluded.perk,
    -- A new name or website is looked at again
    status = case when p.status = 'approved' and (p.name is distinct from excluded.name or p.website is distinct from excluded.website) then 'pending' else p.status end;
end $$;
-- The partner's own events, with how many members are going. Numbers only.
create or replace function public.partner_events()
returns table (id uuid, title text, starts_at timestamptz, ends_at timestamptz, venue text, city text, state text, dress_code text, details text,
  flyer_path text, flyer_review text, flyer_notes text, status text, going int, interested int, saved int)
language sql stable security definer set search_path = public as $$
  select e.id, e.title, e.starts_at, e.ends_at, e.venue, e.city, e.state, e.dress_code, e.details, e.flyer_path, e.flyer_review, e.flyer_notes, e.status,
    (select count(*)::int from public.event_rsvps r where r.event_id = e.id and r.status = 'going'),
    (select count(*)::int from public.event_rsvps r where r.event_id = e.id and r.status = 'interested'),
    (select count(*)::int from public.saved_events s where s.event_id = e.id)
  from public.events e where e.host_id = auth.uid() and exists (select 1 from public.partners p where p.id = auth.uid())
    and e.ends_at > now() - interval '60 days' order by e.starts_at limit 200;
$$;
create or replace function public.partner_event_edit(p_id uuid, p_title text, p_starts timestamptz, p_ends timestamptz, p_venue text, p_city text, p_state text, p_dress text, p_details text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_partner() then raise exception 'not_allowed'; end if;
  if p_starts <= now() or p_starts > now() + interval '180 days' or p_ends <= p_starts or p_ends - p_starts > interval '3 days' then raise exception 'bad_dates'; end if;
  update public.events set title = btrim(p_title), starts_at = p_starts, ends_at = p_ends, venue = btrim(p_venue), city = btrim(p_city), state = btrim(p_state),
    dress_code = nullif(btrim(p_dress), ''), details = btrim(p_details) where id = p_id and host_id = auth.uid();
  if not found then raise exception 'not_allowed'; end if;
end $$;
-- What members see
create or replace function public.partner_list()
returns table (id uuid, name text, kind text, city text, state text, website text, about text, perk text, upcoming int)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.kind, p.city, p.state, p.website, p.about, p.perk,
    (select count(*)::int from public.events e where e.host_id = p.id and e.status = 'approved' and e.ends_at > now())
  from public.partners p where p.status = 'approved' and (public.is_approved() or public.is_admin()) order by lower(p.name);
$$;
-- Admin
create or replace function public.partner_admin_list()
returns table (id uuid, email text, name text, kind text, city text, state text, website text, contact_name text, about text, perk text, status text, free_until date, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, p.name, p.kind, p.city, p.state, p.website, p.contact_name, p.about, p.perk, p.status, p.free_until, p.created_at
  from public.partners p join auth.users u on u.id = p.id where public.is_admin() order by (p.status = 'pending') desc, p.created_at desc;
$$;
create or replace function public.partner_set_status(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'not_allowed'; end if;
  update public.partners set status = p_status,
    free_until = case when p_status = 'approved' and free_until is null then (current_date + interval '6 months')::date else free_until end where id = p_id;
end $$;

-- Events: approved partners may post; a partner who is suspended or under review drops out of sight
drop policy if exists "see events" on public.events;
create policy "see events" on public.events for select
  using (host_id = auth.uid() or public.is_admin()
    or (public.can_browse() and status = 'approved' and ends_at > now() and not public.is_blocked(host_id) and public.host_ok(host_id)));
drop policy if exists "post event" on public.events;
create policy "post event" on public.events for insert
  with check (host_id = auth.uid() and (public.is_approved() or public.partner_can_post()) and starts_at > now()
    and starts_at <= now() + interval '180 days' and ends_at - starts_at <= interval '3 days'
    and (flyer_path is null or flyer_path like auth.uid()::text || '/%'));
create or replace function public.flyer_in_use(p_path text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.events e where e.flyer_path = p_path);
$$;
drop policy if exists "event flyers upload" on storage.objects;
create policy "event flyers upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'event-flyers' and (storage.foldername(objects.name))[1] = auth.uid()::text and (public.is_approved() or public.is_partner())
    and not public.flyer_in_use(objects.name));

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and (p.proname like 'partner\_%' or p.proname in ('is_partner', 'host_ok', 'flyer_in_use')) loop
    execute 'revoke all on function ' || f || ' from public, anon';
    execute 'grant execute on function ' || f || ' to authenticated, service_role';
  end loop;
end $$;
commit;
