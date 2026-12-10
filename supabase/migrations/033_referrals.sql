-- Referral program: a member sees who applied with her invite link, and referred members carry a
-- "Referred member · Verified" badge. Free months are earned once a referred member's first payment
-- clears (payments are not live yet, so first_paid_at stays empty until CCBill is connected). Capped at 12.
begin;

alter table public.applications add column if not exists first_paid_at timestamptz;

-- The member's own referrals: username, status and whether their first payment has cleared.
create or replace function public.my_referrals()
returns table (username text, status text, applied_at timestamptz, paid boolean)
language sql stable security definer set search_path = public as $$
  select a.username, a.status, a.created_at, a.first_paid_at is not null
  from public.applications a
  where lower(a.answers->>'referral') = (select lower(m.username) from public.applications m where m.id = auth.uid())
    and a.id <> auth.uid()
  order by a.created_at desc;
$$;
revoke all on function public.my_referrals() from public, anon;
grant execute on function public.my_referrals() to authenticated;

-- Which of these members joined through another member's invite. Never says who referred them.
create or replace function public.referred_ids(ids uuid[])
returns setof uuid
language sql stable security definer set search_path = public as $$
  select a.id from public.applications a
  where a.id = any(ids) and public.is_approved()
    and exists (select 1 from public.applications r
                where lower(r.username) = lower(a.answers->>'referral') and r.status = 'approved' and r.id <> a.id);
$$;
revoke all on function public.referred_ids(uuid[]) from public, anon;
grant execute on function public.referred_ids(uuid[]) to authenticated;

commit;
