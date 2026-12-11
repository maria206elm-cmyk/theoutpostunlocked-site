-- Insights shows every approved review, newest first (was the latest 3)
create or replace function public.partner_insights(p_days int)
returns jsonb language sql stable security definer set search_path = public as $$
  with d as (select greatest(1, least(coalesce(p_days, 30), 365)) n)
  select jsonb_build_object(
    'days', (select n from d),
    'counts', (select coalesce(jsonb_object_agg(c.kind, c.t), '{}'::jsonb) from (select k.kind, sum(k.n) t from public.partner_clicks k, d
       where k.partner_id = auth.uid() and k.day > current_date - d.n group by k.kind) c),
    'before', (select coalesce(sum(k.n), 0) from public.partner_clicks k, d
       where k.partner_id = auth.uid() and k.kind = 'view' and k.day <= current_date - d.n and k.day > current_date - 2 * d.n),
    'likes', (select count(*) from public.partner_likes l where l.partner_id = auth.uid()),
    'saves', (select count(*) from public.saved_partners s where s.partner_id = auth.uid()),
    'reviews', (select count(*) from public.partner_reviews r where r.partner_id = auth.uid() and r.status = 'approved'),
    'latest', (select jsonb_agg(x) from (select r.body, r.created_at from public.partner_reviews r
       where r.partner_id = auth.uid() and r.status = 'approved' order by r.created_at desc limit 200) x))
  where public.is_partner();
$$;
