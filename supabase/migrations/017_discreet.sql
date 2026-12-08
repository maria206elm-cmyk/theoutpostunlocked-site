-- Discreet add-on (paid, $2.50/month): lets a member keep blurred photos.
-- Discreet profiles carry a badge, sort after members who show their faces, and can be hidden in Search.
alter table public.profiles add column if not exists discreet boolean not null default false;

-- Only the admin (or the payment system) can turn Discreet on or off
create or replace function public.discreet_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    if tg_op = 'INSERT' then new.discreet := false; else new.discreet := old.discreet; end if;
  end if;
  return new;
end $$;
drop trigger if exists discreet_lock on public.profiles;
create trigger discreet_lock before insert or update on public.profiles
  for each row execute function public.discreet_lock();

-- Discreet members sort after everyone else near you
create or replace function public.near_me(lim int default 12)
returns table (id uuid, miles int) language sql stable security definer set search_path = public as $$
  select p.id, public.miles_between(m.lat, m.lng, p.lat, p.lng)
  from public.profiles m, public.profiles p
  where m.id = auth.uid() and m.lat is not null and p.lat is not null and public.visible_member(p)
  order by p.discreet asc, 2 asc, p.updated_at desc limit least(lim, 50);
$$;
