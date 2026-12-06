alter table public.applications add column if not exists photo_status text not null default 'not_checked';
alter table public.applications add column if not exists photo_result jsonb;
alter table public.applications add column if not exists photo_checked_at timestamptz;
