-- Feed: members can post a review of a place (its name is kept in trip_city).
begin;
alter table public.feed_posts drop constraint if exists feed_posts_kind_check;
alter table public.feed_posts add constraint feed_posts_kind_check check (kind in ('post', 'poll', 'trip', 'review'));
create or replace function public.feed_post(p_kind text, p_body text, p_options text[] default '{}', p_trip_city text default null,
  p_from date default null, p_to date default null, p_photo text default null, p_audience text default 'all')
returns uuid language plpgsql security definer set search_path = public as $$
declare new_id uuid; opts text[] := '{}'; o text; b text := btrim(coalesce(p_body, '')); c text := nullif(btrim(coalesce(p_trip_city, '')), '');
begin
  if not public.feed_ok() or not public.is_approved() then raise exception 'not_allowed'; end if;
  perform pg_advisory_xact_lock(hashtext('feed:' || auth.uid()::text));
  if (select count(*) from public.feed_posts f where f.user_id = auth.uid() and f.created_at > now() - interval '24 hours') >= 3 then raise exception 'feed_limit'; end if;
  foreach o in array coalesce(p_options, '{}') loop
    if btrim(o) <> '' then opts := opts || left(btrim(o), 60); end if;
  end loop;
  if p_kind = 'poll' and (b = '' or cardinality(opts) not between 2 and 4) then raise exception 'poll_needs'; end if;
  if p_kind = 'trip' and (c is null or char_length(c) > 60 or p_from is null or p_to is null or p_to < p_from or p_to < current_date
    or p_from > current_date + 365 or p_to - p_from > 60) then raise exception 'trip_needs'; end if;
  if p_kind = 'review' and (b = '' or c is null or char_length(c) > 60) then raise exception 'review_needs'; end if;
  if p_kind = 'post' and b = '' and p_photo is null then raise exception 'empty'; end if;
  if public.contains_contact(b) or public.contains_contact(c) or exists (select 1 from unnest(opts) x where public.contains_contact(x)) then raise exception 'contact_details'; end if;
  if p_photo is not null and p_photo not like auth.uid()::text || '/%' then raise exception 'not_allowed'; end if;
  insert into public.feed_posts (user_id, kind, body, options, trip_city, trip_from, trip_to, photo_path, audience)
    values (auth.uid(), p_kind, b, case when p_kind = 'poll' then opts else '{}' end,
      case when p_kind in ('trip', 'review') then c end, case when p_kind = 'trip' then p_from end, case when p_kind = 'trip' then p_to end,
      case when p_kind in ('post', 'review') then p_photo end, case when p_audience = 'friends' then 'friends' else 'all' end)
    returning id into new_id;
  return new_id;
end $$;
commit;
