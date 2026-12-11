-- Membership growth by city: the funnel (applied, approved, ID-checked, active), the mix (couples vs singles),
-- referrals, 30-day retention, and a monthly goal per city that Mia sets.
begin;
create table if not exists public.city_goals (
  city_key text primary key,
  city text not null,
  monthly_goal int not null check (monthly_goal between 0 and 100000),
  updated_at timestamptz not null default now()
);
alter table public.city_goals enable row level security;
revoke all on public.city_goals from anon, authenticated;
grant all on public.city_goals to service_role;

create or replace function public.admin_set_city_goal(p_city text, p_goal int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_allowed'; end if;
  if p_goal is null or p_goal <= 0 then delete from public.city_goals where city_key = lower(btrim(p_city)); return; end if;
  insert into public.city_goals (city_key, city, monthly_goal) values (lower(btrim(p_city)), btrim(p_city), p_goal)
    on conflict (city_key) do update set monthly_goal = excluded.monthly_goal, city = excluded.city, updated_at = now();
end $$;

create or replace function public.admin_city_growth(p_days int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_days, 30), 365)));
  m0 timestamptz := date_trunc('month', now() at time zone 'America/Chicago') at time zone 'America/Chicago'; r jsonb;
begin
  if not public.is_admin() then raise exception 'not_allowed'; end if;
  with a as (
    select lower(btrim(x.answers->>'city')) k, x.answers->>'city' city, x.answers->>'country' region, x.status, x.created_at, x.id_checked_at,
      public.referrer_of(x.answers->>'referral') is not null referred, f.is_couple,
      exists (select 1 from public.member_presence pr where pr.user_id = x.id and pr.last_seen_at > now() - interval '7 days') active
    from public.applications x left join public.profiles f on f.id = x.id
    where coalesce(btrim(x.answers->>'city'), '') <> ''
  ), g as (
    select k, min(city) city, min(region) region,
      count(*) filter (where created_at > since) applied,
      count(*) filter (where created_at > since and status = 'approved') approved,
      count(*) filter (where created_at > since and id_checked_at is not null) checked,
      count(*) filter (where created_at > since and referred) referred,
      count(*) filter (where status = 'approved' and active) active,
      count(*) filter (where status = 'approved' and is_couple) couples,
      count(*) filter (where status = 'approved' and is_couple is false) singles,
      count(*) filter (where status = 'approved' and created_at < now() - interval '30 days') old,
      count(*) filter (where status = 'approved' and created_at < now() - interval '30 days' and active) kept,
      count(*) filter (where status = 'approved' and created_at >= m0) month_new
    from a group by k
  ), keys as (select k from g union select city_key from public.city_goals)
  select coalesce(jsonb_agg(jsonb_build_object('city', coalesce(g.city, cg.city), 'region', g.region, 'applied', coalesce(g.applied, 0), 'approved', coalesce(g.approved, 0),
      'checked', coalesce(g.checked, 0), 'referred', coalesce(g.referred, 0), 'active', coalesce(g.active, 0), 'couples', coalesce(g.couples, 0), 'singles', coalesce(g.singles, 0),
      'retention', case when coalesce(g.old, 0) > 0 then round(100.0 * g.kept / g.old) end, 'month_new', coalesce(g.month_new, 0), 'goal', cg.monthly_goal)
      order by cg.monthly_goal is null, coalesce(g.applied, 0) desc, coalesce(g.couples, 0) + coalesce(g.singles, 0) desc), '[]'::jsonb)
  into r from keys left join g on g.k = keys.k left join public.city_goals cg on cg.city_key = keys.k;
  return r;
end $$;
revoke all on function public.admin_set_city_goal(text, integer) from public, anon;
revoke all on function public.admin_city_growth(integer) from public, anon;
grant execute on function public.admin_set_city_goal(text, integer) to authenticated;
grant execute on function public.admin_city_growth(integer) to authenticated;
commit;
