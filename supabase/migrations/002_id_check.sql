-- ID verification (Didit): session tracking and results
alter table public.applications add column if not exists id_session_id text;
alter table public.applications add column if not exists id_checked_at timestamptz;
alter table public.applications add column if not exists id_result jsonb;
alter table public.applications add column if not exists flags text[] not null default '{}';

create index if not exists applications_id_session_idx on public.applications (id_session_id);
