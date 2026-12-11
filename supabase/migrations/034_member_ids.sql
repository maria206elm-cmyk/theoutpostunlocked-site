-- Member ID numbers (start at 1001) as the backup to the QR code: theoutpostunlocked.com/k/<id>.
-- A referral can be a username or a member ID. Referred members also get a welcome free month.
begin;

create sequence if not exists public.member_no_seq start 1001;
alter table public.applications add column if not exists member_no bigint unique;
update public.applications a set member_no = s.n
  from (select id, 1000 + row_number() over (order by created_at, id) as n from public.applications where member_no is null) s
  where a.id = s.id;
select setval('public.member_no_seq', greatest(1001, coalesce((select max(member_no) + 1 from public.applications), 1001)), false);
alter table public.applications alter column member_no set default nextval('public.member_no_seq');

-- referral text -> the referring application (by username or member ID)
create or replace function public.referrer_of(ref text)
returns uuid language sql stable security definer set search_path = public as $$
  select r.id from public.applications r
  where ref is not null and (lower(r.username) = lower(ref) or r.member_no::text = ref)
  limit 1;
$$;
revoke all on function public.referrer_of(text) from public, anon;

create or replace function public.my_referrals()
returns table (username text, status text, applied_at timestamptz, paid boolean)
language sql stable security definer set search_path = public as $$
  select a.username, a.status, a.created_at, a.first_paid_at is not null
  from public.applications a
  where public.referrer_of(a.answers->>'referral') = auth.uid() and a.id <> auth.uid()
  order by a.created_at desc;
$$;
revoke all on function public.my_referrals() from public, anon;
grant execute on function public.my_referrals() to authenticated;

create or replace function public.referred_ids(ids uuid[])
returns setof uuid
language sql stable security definer set search_path = public as $$
  select a.id from public.applications a
  join public.applications r on r.id = public.referrer_of(a.answers->>'referral')
  where a.id = any(ids) and public.is_approved() and r.status = 'approved' and r.id <> a.id;
$$;
revoke all on function public.referred_ids(uuid[]) from public, anon;
grant execute on function public.referred_ids(uuid[]) to authenticated;

commit;
