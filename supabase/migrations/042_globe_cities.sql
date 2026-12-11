-- The glowing globe on Search: member cities only, never exact spots. A city shows once it has 3 or more
-- approved members; its position is the members' average, rounded to about 10 km.
create or replace function public.globe_cities()
returns table (city text, lat double precision, lng double precision, members int)
language sql stable security definer set search_path = public as $$
  select min(f.city), round(avg(m.lat)::numeric, 1)::float8, round(avg(m.lng)::numeric, 1)::float8, count(*)::int
  from public.profiles f join public.member_private m on m.id = f.id join public.applications a on a.id = f.id
  where public.can_browse() and a.status = 'approved' and m.lat is not null and m.lng is not null and coalesce(btrim(f.city), '') <> ''
  group by lower(btrim(f.city)) having count(*) >= 3;
$$;
revoke all on function public.globe_cities() from public, anon;
grant execute on function public.globe_cities() to authenticated;
