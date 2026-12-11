-- Admin Stats: one row per city with new partners, live partners, kinds near the 6-per-kind cap,
-- creator/ambassador applications and member applications. Busiest city first.
create or replace function public.admin_city_stats(p_days int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_days, 30), 365))); r jsonb;
begin
  if not public.is_admin() then raise exception 'not_allowed'; end if;
  with src as (
    select lower(btrim(p.city)) k, p.city c, p.state s, 'partner' t, p.status st, p.created_at at, p.kind kind, null::text[] roles from public.partners p where p.city is not null
    union all select lower(btrim(w.city)), w.city, w.state, 'work', w.status, w.created_at, null, w.roles from public.work_applications w
    union all select lower(btrim(a.answers->>'city')), a.answers->>'city', a.answers->>'country', 'member', a.status, a.created_at, null, null from public.applications a where coalesce(btrim(a.answers->>'city'), '') <> ''
  ), g as (
    select k, min(c) city, min(s) region,
      count(*) filter (where t = 'partner' and at > since) new_partners,
      count(*) filter (where t = 'partner' and st = 'approved') live_partners,
      count(*) filter (where t = 'work' and at > since and 'Creator' = any(roles)) creators,
      count(*) filter (where t = 'work' and at > since and 'Ambassador' = any(roles)) ambassadors,
      count(*) filter (where t = 'work' and st = 'approved') work_approved,
      count(*) filter (where t = 'member' and at > since) members
    from src group by k
  ), caps as (
    select lower(btrim(p.city)) k, string_agg(p.kind || ' ' || n || '/6', ', ' order by n desc) near
    from (select city, kind, count(*) n from public.partners where status = 'approved' group by city, kind having count(*) >= 5) p group by lower(btrim(p.city))
  )
  select coalesce(jsonb_agg(jsonb_build_object('city', g.city, 'region', g.region, 'new_partners', g.new_partners, 'live_partners', g.live_partners,
      'creators', g.creators, 'ambassadors', g.ambassadors, 'work_approved', g.work_approved, 'members', g.members, 'near_cap', caps.near)
      order by (g.new_partners + g.creators + g.ambassadors + g.members) desc, g.live_partners desc, g.city), '[]'::jsonb)
  into r from g left join caps on caps.k = g.k
  where g.new_partners + g.live_partners + g.creators + g.ambassadors + g.work_approved + g.members > 0;
  return r;
end $$;
revoke all on function public.admin_city_stats(integer) from public, anon;
grant execute on function public.admin_city_stats(integer) to authenticated;
