-- Members like a partner's page, and other members see who did. The business sees a number, never names.
begin;
create table if not exists public.partner_likes (
  partner_id uuid not null references public.partners(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (partner_id, user_id)
);
alter table public.partner_likes enable row level security;
revoke all on public.partner_likes from anon, authenticated;
grant all on public.partner_likes to service_role;
create or replace function public.partner_like(p_id uuid, p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.can_browse(), false) then raise exception 'not_allowed'; end if;
  if p_on then insert into public.partner_likes (partner_id, user_id) select p.id, auth.uid() from public.partners p where p.id = p_id and p.status = 'approved' on conflict do nothing;
  else delete from public.partner_likes l where l.partner_id = p_id and l.user_id = auth.uid(); end if;
end $$;
-- Only members the viewer is allowed to see: nobody hidden or blocked
create or replace function public.partner_likers(p_id uuid)
returns table (id uuid) language sql stable security definer set search_path = public as $$
  select l.user_id from public.partner_likes l join public.profiles f on f.id = l.user_id join public.partners p on p.id = l.partner_id
  where l.partner_id = p_id and p.status = 'approved' and public.can_browse() and (l.user_id = auth.uid() or public.visible_member(f))
  order by l.created_at desc limit 60;
$$;
create or replace function public.partner_me()
returns jsonb language sql stable security definer set search_path = public as $$
  select (to_jsonb(p) - array['review_notes', 'trusted', 'rev', 'photo_adds']) || jsonb_build_object(
    'photos', public.partner_photo_list(p.id, true),
    'clicks', (select coalesce(jsonb_object_agg(c.kind, c.t), '{}'::jsonb) from (select k.kind, sum(k.n) t from public.partner_clicks k where k.partner_id = p.id and k.day > current_date - 30 group by k.kind) c),
    'likes', (select count(*) from public.partner_likes l where l.partner_id = p.id),
    'saves', (select count(*) from public.saved_partners s where s.partner_id = p.id))
  from public.partners p where p.id = auth.uid();
$$;
drop function if exists public.partner_list();
create function public.partner_list()
returns table (id uuid, name text, kind text, city text, state text, website text, join_url text, about text, perk text, welcome text[], hours text, cover text, dress text,
  inside text[], first_time text, address text, founding boolean, photos jsonb, upcoming int, saved boolean, likes int, liked boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.kind, p.city, p.state, p.website, p.join_url, p.about, p.perk, p.welcome, p.hours, p.cover, p.dress, p.inside, p.first_time,
    case when p.show_address then p.address end, p.free_until is not null, public.partner_photo_list(p.id, false),
    (select count(*)::int from public.events e where e.host_id = p.id and e.status = 'approved' and e.ends_at > now()),
    exists (select 1 from public.saved_partners s where s.owner_id = auth.uid() and s.partner_id = p.id),
    (select count(*)::int from public.partner_likes l where l.partner_id = p.id), exists (select 1 from public.partner_likes l where l.partner_id = p.id and l.user_id = auth.uid())
  from public.partners p where p.status = 'approved' and (public.is_approved() or public.is_admin()) order by lower(p.name);
$$;
do $$ declare f text; begin
  foreach f in array array['partner_like(uuid, boolean)', 'partner_likers(uuid)', 'partner_me()', 'partner_list()'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated, service_role';
  end loop;
end $$;
commit;
