-- ID checks that could not be erased at Didit during account deletion; retried on later deletions.
-- Server only: row level security is on with no policies, so members can't read it.
create table if not exists public.id_erase_queue (
  session_id text primary key,
  queued_at timestamptz not null default now()
);
alter table public.id_erase_queue enable row level security;
revoke all on public.id_erase_queue from anon, authenticated;
