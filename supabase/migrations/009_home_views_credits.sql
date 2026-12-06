-- Home screen: who viewed me, credits, and unlocking how many times someone viewed me.

-- ---------- profile views ----------
create table if not exists public.profile_views (
  viewer_id uuid not null references auth.users(id) on delete cascade,
  viewed_id uuid not null references auth.users(id) on delete cascade,
  views int not null default 1,
  anonymous boolean not null default false,   -- viewer turned off "Show members that I viewed their profile"
  first_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  primary key (viewer_id, viewed_id),
  check (viewer_id <> viewed_id)
);
create index if not exists profile_views_viewed_idx on public.profile_views (viewed_id, last_at desc);
alter table public.profile_views enable row level security;
-- No direct reads: members use my_viewers(), which hides counts until unlocked.

create or replace function public.record_view(viewed uuid)
returns void language plpgsql security definer set search_path = public as $$
declare anon boolean;
begin
  if auth.uid() is null or viewed = auth.uid() or not public.is_approved() or public.is_blocked(viewed) then return; end if;
  select coalesce((privacy->>'show_views')::boolean, true) = false into anon from public.member_settings where id = auth.uid();
  insert into public.profile_views (viewer_id, viewed_id, anonymous)
  values (auth.uid(), viewed, coalesce(anon, false))
  on conflict (viewer_id, viewed_id) do update
    set views = public.profile_views.views + 1, last_at = now(), anonymous = coalesce(anon, false);
end $$;

-- ---------- credits ----------
create table if not exists public.member_credits (
  user_id uuid primary key references auth.users(id) on delete cascade,
  balance int not null default 0 check (balance >= 0),
  updated_at timestamptz not null default now()
);
alter table public.member_credits enable row level security;
drop policy if exists "own credits" on public.member_credits;
create policy "own credits" on public.member_credits for select using (user_id = auth.uid());

create table if not exists public.credit_events (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  delta int not null,
  reason text not null,           -- validation_published · unlock_views · purchase
  ref uuid,
  created_at timestamptz not null default now(),
  unique (user_id, reason, ref)
);
alter table public.credit_events enable row level security;
drop policy if exists "own credit history" on public.credit_events;
create policy "own credit history" on public.credit_events for select using (user_id = auth.uid());

create or replace function public.add_credits(uid uuid, amount int, why text, refid uuid)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  insert into public.credit_events (user_id, delta, reason, ref) values (uid, amount, why, refid);
  insert into public.member_credits (user_id, balance) values (uid, greatest(amount, 0))
  on conflict (user_id) do update set balance = public.member_credits.balance + amount, updated_at = now();
  return true;
exception when unique_violation then return false;   -- already credited for this
end $$;
revoke all on function public.add_credits(uuid, int, text, uuid) from public, anon, authenticated;

-- Earn 1 credit when a validation you wrote is published by the member it's about (once per validation).
create or replace function public.validation_credit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'published' and (tg_op = 'INSERT' or old.status is distinct from 'published') then
    perform public.add_credits(new.author_id, 1, 'validation_published', new.id);
  end if;
  return new;
end $$;
drop trigger if exists validation_credit on public.validations;
create trigger validation_credit after insert or update on public.validations
  for each row execute function public.validation_credit();

-- ---------- unlock "how many times" for one viewer (1 credit, once) ----------
create table if not exists public.view_unlocks (
  owner_id uuid not null references auth.users(id) on delete cascade,
  viewer_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (owner_id, viewer_id)
);
alter table public.view_unlocks enable row level security;
drop policy if exists "own unlocks" on public.view_unlocks;
create policy "own unlocks" on public.view_unlocks for select using (owner_id = auth.uid());

create or replace function public.unlock_view_count(viewer uuid)
returns int language plpgsql security definer set search_path = public as $$
declare bal int; n int;
begin
  if not public.is_approved() then raise exception 'not allowed'; end if;
  select views into n from public.profile_views where viewer_id = viewer and viewed_id = auth.uid() and not anonymous;
  if n is null then raise exception 'no views'; end if;
  if exists (select 1 from public.view_unlocks where owner_id = auth.uid() and viewer_id = viewer) then return n; end if;
  select balance into bal from public.member_credits where user_id = auth.uid() for update;
  if coalesce(bal, 0) < 1 then raise exception 'not enough credits'; end if;
  update public.member_credits set balance = balance - 1, updated_at = now() where user_id = auth.uid();
  insert into public.credit_events (user_id, delta, reason, ref) values (auth.uid(), -1, 'unlock_views', viewer);
  insert into public.view_unlocks (owner_id, viewer_id) values (auth.uid(), viewer);
  return n;
end $$;

-- ---------- who viewed me ----------
create or replace function public.my_viewers()
returns table (viewer_id uuid, last_at timestamptz, views int, unlocked boolean)
language sql stable security definer set search_path = public as $$
  select v.viewer_id, v.last_at,
         case when u.viewer_id is not null then v.views end,
         u.viewer_id is not null
  from public.profile_views v
  left join public.view_unlocks u on u.owner_id = v.viewed_id and u.viewer_id = v.viewer_id
  where v.viewed_id = auth.uid() and not v.anonymous and not public.is_blocked(v.viewer_id)
  order by v.last_at desc
  limit 50;
$$;
