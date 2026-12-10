-- Legal business name, so the admin can look a partner up in state records. Members never see it.
begin;
alter table public.partners add column if not exists legal_name text check (char_length(legal_name) between 2 and 120);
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
  j := j || jsonb_build_object('welcome', case when jsonb_typeof(p->'welcome') = 'array' then p->'welcome' else '[]' end,
    'inside', case when jsonb_typeof(p->'inside') = 'array' then p->'inside' else '[]' end, 'show_address', coalesce((p->>'show_address')::boolean, false));
  n := jsonb_populate_record(null::public.partners, j);
  if cardinality(n.welcome) = 0 or n.hours is null or n.phone is null or n.legal_name is null then raise exception 'missing'; end if;
  insert into public.partners as q (id, name, kind, city, state, website, contact_name, about, perk, welcome, hours, cover, dress, inside, first_time, address, show_address, join_url, phone, years, socials, legal_name)
    values (me, n.name, n.kind, n.city, n.state, n.website, n.contact_name, n.about, n.perk, n.welcome, n.hours, n.cover, n.dress, n.inside, n.first_time, n.address, n.show_address, n.join_url, n.phone, n.years, n.socials, n.legal_name)
  on conflict (id) do update set name = excluded.name, kind = excluded.kind, city = excluded.city, state = excluded.state, website = excluded.website,
    contact_name = excluded.contact_name, about = excluded.about, perk = excluded.perk, welcome = excluded.welcome, hours = excluded.hours, cover = excluded.cover,
    dress = excluded.dress, inside = excluded.inside, first_time = excluded.first_time, address = excluded.address, show_address = excluded.show_address,
    join_url = excluded.join_url, phone = excluded.phone, years = excluded.years, socials = excluded.socials, legal_name = excluded.legal_name, rev = q.rev + 1, review_notes = null,
    -- A new name or link has to earn trust again; any change in words members can see goes back through the check
    trusted = q.trusted and (q.name, q.website, q.join_url) is not distinct from (excluded.name, excluded.website, excluded.join_url),
    status = case when (q.name, q.website, q.join_url, q.about, q.perk, q.city, q.state, q.hours, q.cover, q.dress, q.first_time, q.address)
      is distinct from (excluded.name, excluded.website, excluded.join_url, excluded.about, excluded.perk, excluded.city, excluded.state, excluded.hours, excluded.cover, excluded.dress, excluded.first_time, excluded.address) then 'pending' else q.status end;
end $$;

drop function if exists public.partner_admin_list();
create function public.partner_admin_list()
returns table (id uuid, email text, name text, kind text, city text, state text, website text, join_url text, contact_name text, phone text, years text, socials text, legal_name text, about text, perk text,
  welcome text[], hours text, cover text, dress text, inside text[], first_time text, address text, show_address boolean, photos jsonb, clicks int,
  status text, free_until date, review_notes text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, p.name, p.kind, p.city, p.state, p.website, p.join_url, p.contact_name, p.phone, p.years, p.socials, p.legal_name, p.about, p.perk,
    p.welcome, p.hours, p.cover, p.dress, p.inside, p.first_time, p.address, p.show_address, public.partner_photo_list(p.id, true),
    (select coalesce(sum(c.n), 0)::int from public.partner_clicks c where c.partner_id = p.id), p.status, p.free_until, p.review_notes, p.created_at
  from public.partners p join auth.users u on u.id = p.id where public.is_admin() order by (p.status = 'pending') desc, p.created_at desc;
$$;
revoke all on function public.partner_admin_list() from public, anon;
grant execute on function public.partner_admin_list() to authenticated, service_role;
commit;
