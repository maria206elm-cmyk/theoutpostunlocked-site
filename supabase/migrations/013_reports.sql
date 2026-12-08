-- Member reports: a member reports a profile; only the admin can read and act on reports.
create table if not exists public.member_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  reported_id uuid not null references auth.users(id) on delete cascade,
  reason text not null check (reason in ('fake', 'harassment', 'nudity', 'underage', 'other')),
  note text check (char_length(note) <= 500),
  status text not null default 'open' check (status in ('open', 'dismissed', 'suspended')),
  reporter_username text,
  reported_username text,
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  check (reporter_id <> reported_id)
);
alter table public.member_reports enable row level security;

create or replace function public.member_reports_names()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  select username into new.reporter_username from public.applications where id = new.reporter_id;
  select username into new.reported_username from public.applications where id = new.reported_id;
  return new;
end $$;
drop trigger if exists member_reports_names on public.member_reports;
create trigger member_reports_names before insert on public.member_reports
  for each row execute function public.member_reports_names();

drop policy if exists "members file reports" on public.member_reports;
create policy "members file reports" on public.member_reports for insert
  with check (reporter_id = auth.uid() and public.is_approved() and status = 'open' and reviewed_at is null);
drop policy if exists "admin manages reports" on public.member_reports;
create policy "admin manages reports" on public.member_reports for all
  using (public.is_admin()) with check (public.is_admin());
