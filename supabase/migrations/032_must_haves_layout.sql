-- Mia's Must-Haves layout: one featured "top pick" with a hero photo, then a grid. Each pick can have a photo, a logo,
-- a pull-quote in Mia's voice and "Mia's take". Images live in a public bucket only the admin can write to.
begin;
alter table public.must_haves
  add column if not exists quote text check (quote is null or char_length(quote) <= 160),
  add column if not exists take text check (take is null or char_length(take) <= 400),
  add column if not exists featured boolean not null default false,
  add column if not exists photo_path text,
  add column if not exists logo_path text;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('must-haves', 'must-haves', true, 5242880, array['image/jpeg', 'image/png', 'image/webp']) on conflict (id) do nothing;
drop policy if exists "must haves images admin" on storage.objects;
create policy "must haves images admin" on storage.objects for all to authenticated
  using (bucket_id = 'must-haves' and public.is_admin()) with check (bucket_id = 'must-haves' and public.is_admin());
commit;
