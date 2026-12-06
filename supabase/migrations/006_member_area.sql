-- Member area: profiles, photos (public + private album), private album access.

create or replace function public.is_approved(uid uuid default auth.uid())
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.applications where id = uid and status = 'approved');
$$;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null,
  is_couple boolean not null default false,
  city text, country text,
  about text,
  looking_for text[] not null default '{}',      -- women, couples
  connection text[] not null default '{}',       -- casual, ongoing, friendship, travel, ...
  her jsonb not null default '{}'::jsonb,
  him jsonb not null default '{}'::jsonb,
  completed boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.profiles enable row level security;

drop policy if exists "approved members see completed profiles" on public.profiles;
create policy "approved members see completed profiles" on public.profiles for select
  using (id = auth.uid() or public.is_admin() or (public.is_approved() and completed));
drop policy if exists "member creates own profile" on public.profiles;
create policy "member creates own profile" on public.profiles for insert
  with check (id = auth.uid() and public.is_approved());
drop policy if exists "member edits own profile" on public.profiles;
create policy "member edits own profile" on public.profiles for update
  using (id = auth.uid() and public.is_approved()) with check (id = auth.uid());

create table if not exists public.profile_photos (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  path text not null unique,
  is_private boolean not null default false,
  sort int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists profile_photos_user_idx on public.profile_photos (user_id, sort);
alter table public.profile_photos enable row level security;

create table if not exists public.album_access (
  owner_id uuid not null references auth.users(id) on delete cascade,
  viewer_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (owner_id, viewer_id)
);
alter table public.album_access enable row level security;

create or replace function public.can_see_photo(owner uuid, priv boolean)
returns boolean language sql stable security definer set search_path = public as $$
  select owner = auth.uid() or public.is_admin()
    or (public.is_approved() and (not priv or exists (
      select 1 from public.album_access a where a.owner_id = owner and a.viewer_id = auth.uid())));
$$;

drop policy if exists "see allowed photos" on public.profile_photos;
create policy "see allowed photos" on public.profile_photos for select
  using (public.can_see_photo(user_id, is_private));
drop policy if exists "add own photos" on public.profile_photos;
create policy "add own photos" on public.profile_photos for insert
  with check (user_id = auth.uid() and public.is_approved());
drop policy if exists "edit own photos" on public.profile_photos;
create policy "edit own photos" on public.profile_photos for update
  using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "delete own photos" on public.profile_photos;
create policy "delete own photos" on public.profile_photos for delete using (user_id = auth.uid());

drop policy if exists "see own album grants" on public.album_access;
create policy "see own album grants" on public.album_access for select
  using (owner_id = auth.uid() or viewer_id = auth.uid());
drop policy if exists "share own album" on public.album_access;
create policy "share own album" on public.album_access for insert
  with check (owner_id = auth.uid() and public.is_approved() and viewer_id <> auth.uid());
drop policy if exists "unshare own album" on public.album_access;
create policy "unshare own album" on public.album_access for delete using (owner_id = auth.uid());

-- Private storage bucket for member photos; files live under <user id>/...
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('member-photos', 'member-photos', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

drop policy if exists "member photos read" on storage.objects;
create policy "member photos read" on storage.objects for select to authenticated
  using (bucket_id = 'member-photos' and exists (
    select 1 from public.profile_photos p where p.path = name and public.can_see_photo(p.user_id, p.is_private)));
drop policy if exists "member photos upload" on storage.objects;
create policy "member photos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'member-photos' and (storage.foldername(name))[1] = auth.uid()::text and public.is_approved());
drop policy if exists "member photos delete" on storage.objects;
create policy "member photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'member-photos' and (storage.foldername(name))[1] = auth.uid()::text);

-- Username and couple status always come from the approved application, not the browser.
create or replace function public.profiles_lock_fields()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  select a.username, (a.partner_involvement = 'both') into new.username, new.is_couple
    from public.applications a where a.id = new.id;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists profiles_lock_fields on public.profiles;
create trigger profiles_lock_fields before insert or update on public.profiles
  for each row execute function public.profiles_lock_fields();
