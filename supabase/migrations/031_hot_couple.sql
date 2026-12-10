-- The Lounge side panel: this week's hottest couple = the couple whose photo post got the most keys in the last 7 days.
-- Only posts the viewer is allowed to see, so blocked, hidden and friends-only posts stay out.
create or replace function public.feed_hot_couple()
returns table (post_id uuid, user_id uuid, username text, photo_path text, keys int)
language sql stable security definer set search_path = public as $$
  select p.id, p.user_id, m.username, p.photo_path, (select count(*)::int from public.feed_keys k where k.post_id = p.id) n
  from public.feed_posts p join public.profiles m on m.id = p.user_id
  where p.photo_path is not null and p.review = 'ok' and m.is_couple and p.created_at > now() - interval '7 days' and public.feed_can_see(p)
  order by n desc, p.created_at desc limit 1;
$$;
revoke all on function public.feed_hot_couple() from public, anon;
grant execute on function public.feed_hot_couple() to authenticated, service_role;
