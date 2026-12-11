-- Work With Us: one application for creators (influencers) and ambassadors (verified member couples who recruit
-- and host in their city). Anyone can apply; only the admin reads them. Pay terms are decided later.
begin;
create table if not exists public.work_applications (
  id uuid primary key default gen_random_uuid(),
  roles text[] not null check (cardinality(roles) between 1 and 2 and roles <@ array['Creator', 'Ambassador']),
  name text not null check (char_length(name) between 2 and 80),
  email text not null check (email ~* '^[^\s@]+@[^\s@]+\.[^\s@]+$' and char_length(email) <= 160),
  phone text check (char_length(phone) <= 25),
  city text not null check (char_length(city) between 2 and 60),
  state text not null check (char_length(state) between 2 and 40),
  platforms text[] not null default '{}' check (platforms <@ array['Instagram', 'TikTok', 'X', 'YouTube', 'Reddit', 'OnlyFans', 'Fansly', 'Blog or website', 'Other']),
  links text check (char_length(links) <= 1000),
  audience text check (audience in ('Under 1,000', '1,000 to 5,000', '5,000 to 25,000', '25,000 to 100,000', 'Over 100,000')),
  username text check (char_length(username) <= 40),
  member_id uuid references auth.users(id) on delete set null,
  as_couple text check (as_couple in ('Couple', 'Single woman', 'Single man')),
  host text check (host in ('Yes', 'Maybe', 'No')),
  why text not null check (char_length(why) between 20 and 1000),
  status text not null default 'pending' check (status in ('pending', 'approved', 'declined')),
  notes text,
  created_at timestamptz not null default now()
);
alter table public.work_applications enable row level security;
revoke all on public.work_applications from anon, authenticated;
grant all on public.work_applications to service_role;

-- Public form. An ambassador must name a verified, approved Outpost member account.
create or replace function public.work_apply(p jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare r text[]; mid uuid; u text := nullif(btrim(p->>'username'), '');
begin
  select coalesce(array_agg(x), '{}') into r from jsonb_array_elements_text(case when jsonb_typeof(p->'roles') = 'array' then p->'roles' else '[]' end) x;
  if exists (select 1 from public.work_applications w where lower(w.email) = lower(btrim(p->>'email')) and w.status = 'pending') then return 'already'; end if;
  if (select count(*) from public.work_applications w where w.created_at > now() - interval '1 hour') > 30 then raise exception 'busy'; end if;
  if 'Ambassador' = any(r) then
    select a.id into mid from public.applications a where u is not null and lower(a.username) = lower(u) and a.status = 'approved' limit 1;
    if mid is null then return 'not_member'; end if;
  end if;
  insert into public.work_applications (roles, name, email, phone, city, state, platforms, links, audience, username, member_id, as_couple, host, why)
  values (r, btrim(p->>'name'), lower(btrim(p->>'email')), nullif(btrim(p->>'phone'), ''), btrim(p->>'city'), btrim(p->>'state'),
    coalesce((select array_agg(x) from jsonb_array_elements_text(case when jsonb_typeof(p->'platforms') = 'array' then p->'platforms' else '[]' end) x), '{}'),
    nullif(btrim(p->>'links'), ''), nullif(p->>'audience', ''), u, mid, nullif(p->>'as_couple', ''), nullif(p->>'host', ''), btrim(p->>'why'));
  return 'ok';
end $$;
revoke all on function public.work_apply(jsonb) from public;
grant execute on function public.work_apply(jsonb) to anon, authenticated;

create or replace function public.work_admin_list()
returns setof public.work_applications language sql stable security definer set search_path = public as $$
  select * from public.work_applications where public.is_admin() order by (status = 'pending') desc, created_at desc limit 500;
$$;
create or replace function public.work_set_status(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() or p_status not in ('approved', 'declined', 'pending') then raise exception 'not_allowed'; end if;
  update public.work_applications set status = p_status where id = p_id;
end $$;
revoke all on function public.work_admin_list() from public, anon;
revoke all on function public.work_set_status(uuid, text) from public, anon;
grant execute on function public.work_admin_list() to authenticated;
grant execute on function public.work_set_status(uuid, text) to authenticated;
commit;
