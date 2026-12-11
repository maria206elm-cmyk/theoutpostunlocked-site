-- Admin Stats tab: site-wide totals, partner ranking and referrer ranking for the last N days. Admin only.
create or replace function public.admin_stats(p_days int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d int := greatest(1, least(coalesce(p_days, 30), 365)); since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_days, 30), 365))); r jsonb;
begin
  if not public.is_admin() then raise exception 'not_allowed'; end if;
  select jsonb_build_object(
    'days', d,
    'members', jsonb_build_object(
      'applied', (select count(*) from public.applications a where a.created_at > since),
      'approved', (select count(*) from public.applications a where a.created_at > since and a.status = 'approved'),
      'referred', (select count(*) from public.applications a where a.created_at > since and public.referrer_of(a.answers->>'referral') is not null),
      'total_approved', (select count(*) from public.applications a where a.status = 'approved')),
    'partners', jsonb_build_object(
      'approved', (select count(*) from public.partners p where p.status = 'approved'),
      'waiting', (select count(*) from public.partners p where p.status = 'pending'),
      'new', (select count(*) from public.partners p where p.created_at > since)),
    'clicks', (select coalesce(jsonb_object_agg(c.kind, c.t), '{}'::jsonb) from (select k.kind, sum(k.n) t from public.partner_clicks k where k.day > current_date - d group by k.kind) c),
    'reviews', jsonb_build_object(
      'written', (select count(*) from public.partner_reviews v where v.created_at > since),
      'waiting', (select count(*) from public.partner_reviews v where v.status = 'pending')),
    'likes', (select count(*) from public.partner_likes l where l.created_at > since),
    'work', jsonb_build_object(
      'applied', (select count(*) from public.work_applications w where w.created_at > since),
      'waiting', (select count(*) from public.work_applications w where w.status = 'pending')),
    'top_partners', (select coalesce(jsonb_agg(x order by x.score desc, x.name), '[]'::jsonb) from (
      select p.id, p.name, p.city,
        coalesce(sum(k.n) filter (where k.kind = 'view'), 0) views,
        coalesce(sum(k.n) filter (where k.kind in ('site', 'join')), 0) visits,
        coalesce(sum(k.n) filter (where k.kind = 'treat'), 0) treats,
        (select count(*) from public.partner_likes l where l.partner_id = p.id and l.created_at > since) likes,
        (select count(*) from public.partner_reviews v where v.partner_id = p.id and v.created_at > since) reviews,
        coalesce(sum(k.n), 0) score
      from public.partners p left join public.partner_clicks k on k.partner_id = p.id and k.day > current_date - d
      where p.status = 'approved' group by p.id, p.name, p.city) x),
    'top_referrers', (select coalesce(jsonb_agg(x order by x.referred desc, x.username), '[]'::jsonb) from (
      select m.id, m.username, count(*) referred, count(*) filter (where a.status = 'approved') approved, count(*) filter (where a.first_paid_at is not null) paid
      from public.applications a join public.applications m on m.id = public.referrer_of(a.answers->>'referral')
      where a.created_at > since and m.id <> a.id group by m.id, m.username order by count(*) desc limit 50) x)
  ) into r;
  return r;
end $$;
revoke all on function public.admin_stats(integer) from public, anon;
grant execute on function public.admin_stats(integer) to authenticated;
