-- "Hide from": a member can hide one Eleventh Hour or Let's Make Plans post from chosen members.
-- Hidden members never see the post and are never told. Only the post's owner can read the list.
begin;
create table if not exists public.date_post_hidden (
  post_id uuid not null references public.date_posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (post_id, user_id)
);
alter table public.date_post_hidden enable row level security;
revoke all on public.date_post_hidden from anon;
grant select, insert, delete on public.date_post_hidden to authenticated;
drop policy if exists "owner manages hidden list" on public.date_post_hidden;
create policy "owner manages hidden list" on public.date_post_hidden for all
  using (exists (select 1 from public.date_posts p where p.id = post_id and p.user_id = auth.uid()))
  with check (exists (select 1 from public.date_posts p where p.id = post_id and p.user_id = auth.uid()) and user_id <> auth.uid());

create or replace function public.hidden_from_me(p_post uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.date_post_hidden h where h.post_id = p_post and h.user_id = auth.uid());
$$;
revoke all on function public.hidden_from_me(uuid) from public, anon;
grant execute on function public.hidden_from_me(uuid) to authenticated;

drop policy if exists "see live posts" on public.date_posts;
create policy "see live posts" on public.date_posts for select
  using (user_id = auth.uid() or public.is_admin()
    or (public.can_browse() and ends_at > now() and not public.is_blocked(user_id) and not public.hidden_from_me(id)));

-- Posts and its hidden list are saved together, so a hidden member never catches a glimpse
create or replace function public.date_post_create(p_kind text, p_starts timestamptz, p_ends timestamptz, p_note text, p_place text, p_hide uuid[])
returns uuid language plpgsql security invoker set search_path = public as $$
declare pid uuid;
begin
  insert into public.date_posts (user_id, kind, starts_at, ends_at, note, place) values (auth.uid(), p_kind, p_starts, p_ends, p_note, p_place) returning id into pid;
  insert into public.date_post_hidden (post_id, user_id) select pid, u from unnest(coalesce(p_hide, '{}')) u where u <> auth.uid() on conflict do nothing;
  return pid;
end $$;
revoke all on function public.date_post_create(text, timestamptz, timestamptz, text, text, uuid[]) from public, anon;
grant execute on function public.date_post_create(text, timestamptz, timestamptz, text, text, uuid[]) to authenticated;
commit;
