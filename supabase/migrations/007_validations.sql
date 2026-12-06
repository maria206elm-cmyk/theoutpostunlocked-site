-- Validations: written words from members who have met. Text only, no photos of the writer.
-- One per writer per profile (editable). The profile owner publishes or hides each one.
create table if not exists public.validations (
  id uuid primary key default gen_random_uuid(),
  about_id uuid not null references auth.users(id) on delete cascade,
  author_id uuid not null references auth.users(id) on delete cascade,
  author_username text,
  body text not null check (char_length(body) between 10 and 1000),
  status text not null default 'pending' check (status in ('pending', 'published', 'hidden')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (about_id, author_id)
);
create index if not exists validations_about_idx on public.validations (about_id, status);
alter table public.validations enable row level security;

drop policy if exists "read validations" on public.validations;
create policy "read validations" on public.validations for select
  using (author_id = auth.uid() or about_id = auth.uid() or public.is_admin()
    or (status = 'published' and public.is_approved()));
drop policy if exists "write a validation" on public.validations;
create policy "write a validation" on public.validations for insert
  with check (author_id = auth.uid() and about_id <> auth.uid() and public.is_approved() and status = 'pending');
drop policy if exists "edit or review a validation" on public.validations;
create policy "edit or review a validation" on public.validations for update
  using (author_id = auth.uid() or about_id = auth.uid());
drop policy if exists "remove own validation" on public.validations;
create policy "remove own validation" on public.validations for delete
  using (author_id = auth.uid());

-- Writer can only change the words (which sends it back for approval);
-- the profile owner can only publish or hide. Writer's username comes from their application.
create or replace function public.validations_rules()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    select username into new.author_username from public.applications where id = new.author_id;
    new.status := 'pending';
    return new;
  end if;
  new.about_id := old.about_id; new.author_id := old.author_id;
  new.author_username := old.author_username; new.created_at := old.created_at;
  if auth.uid() = old.author_id then
    if new.body is distinct from old.body then new.status := 'pending'; else new.status := old.status; end if;
  elsif auth.uid() = old.about_id then
    new.body := old.body;
    if new.status not in ('published', 'hidden') then new.status := old.status; end if;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists validations_rules on public.validations;
create trigger validations_rules before insert or update on public.validations
  for each row execute function public.validations_rules();
