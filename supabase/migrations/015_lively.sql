-- Make the member area feel alive: distance, online now, counts on cards, vanilla/adult photos.

-- Location from ZIP (centre of the ZIP code, set by the member's own browser)
alter table public.profiles add column if not exists lat double precision;
alter table public.profiles add column if not exists lng double precision;

-- Vanilla (app-safe) vs adult (website only) photos
alter table public.profile_photos add column if not exists is_adult boolean not null default false;

-- Online presence (only for members who leave "Show when I'm online" on)
create table if not exists public.member_presence (
  user_id uuid primary key references auth.users(id) on delete cascade,
  last_seen_at timestamptz not null default now()
);
alter table public.member_presence enable row level security;

create or replace function public.touch_seen(visible boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if visible then
    insert into public.member_presence (user_id, last_seen_at) values (auth.uid(), now())
      on conflict (user_id) do update set last_seen_at = now();
  else
    delete from public.member_presence where user_id = auth.uid();
  end if;
end $$;

create or replace function public.miles_between(lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision)
returns int language sql immutable as $$
  select case when lat1 is null or lat2 is null then null else
    round(3958.8 * 2 * asin(sqrt(power(sin(radians(lat2 - lat1) / 2), 2)
      + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2))))::int end;
$$;

-- Members a member may see in lists
create or replace function public.visible_member(p public.profiles)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_approved() and p.id <> auth.uid() and p.completed and not p.hidden and not public.is_blocked(p.id);
$$;

create or replace function public.online_ids()
returns setof uuid language sql stable security definer set search_path = public as $$
  select pr.user_id from public.member_presence pr join public.profiles p on p.id = pr.user_id
  where pr.last_seen_at > now() - interval '5 minutes' and public.visible_member(p);
$$;

create or replace function public.near_me(lim int default 12)
returns table (id uuid, miles int) language sql stable security definer set search_path = public as $$
  select p.id, public.miles_between(m.lat, m.lng, p.lat, p.lng)
  from public.profiles m, public.profiles p
  where m.id = auth.uid() and m.lat is not null and p.lat is not null and public.visible_member(p)
  order by 2 asc, p.updated_at desc limit least(lim, 50);
$$;

create or replace function public.card_stats(ids uuid[])
returns table (id uuid, photos int, views int, friends int, vals int, miles int, online boolean)
language sql stable security definer set search_path = public as $$
  select x.id,
    (select count(*)::int from public.profile_photos ph where ph.user_id = x.id and not ph.is_private),
    (select coalesce(sum(v.views), 0)::int from public.profile_views v where v.viewed_id = x.id),
    (select count(*)::int from public.friendships f where f.status = 'accepted' and (f.requester_id = x.id or f.addressee_id = x.id)),
    (select count(*)::int from public.validations va where va.about_id = x.id and va.status = 'published'),
    (select public.miles_between(m.lat, m.lng, p.lat, p.lng) from public.profiles m, public.profiles p where m.id = auth.uid() and p.id = x.id),
    exists (select 1 from public.member_presence pr where pr.user_id = x.id and pr.last_seen_at > now() - interval '5 minutes')
  from unnest(ids[1:200]) as x(id)
  where public.is_approved();
$$;

-- Menu counts
create or replace function public.menu_counts()
returns table (online int, new_week int, hour_today int) language sql stable security definer set search_path = public as $$
  select
    (select count(*)::int from public.online_ids()),
    (select count(*)::int from public.profiles p where p.created_at > now() - interval '7 days' and public.visible_member(p)),
    (select count(*)::int from public.date_posts d where d.kind = 'hour' and d.ends_at > now() and not public.is_blocked(d.user_id))
  where public.is_approved();
$$;
