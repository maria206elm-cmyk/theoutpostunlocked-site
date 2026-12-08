-- Keep conversations on The Outpost: block contact details, review member photos,
-- disappearing photos in Messenger, and signaling for voice/video calls.

-- ===== 1. Contact details blocked everywhere members write =====
create or replace function public.contains_contact(t text)
returns boolean language sql immutable as $$
  select t is not null and (
       t ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'                                   -- email
    or t ~* '(https?://|www\.)'                                                       -- links
    or t ~* '\m[a-z0-9-]+\.(com|net|org|me|io|co|app|link|ly|gg|tv)\M'                -- web addresses
    or t ~  '(\d[\s().\-]*){7,}'                                                      -- phone numbers
    or t ~* '\m(telegram|whatsapp|whats\s*app|wa\.me|t\.me|instagram|insta|ig|snapchat|snap|kik|wickr|discord|onlyfans|fansly|signal\s*app)\M'
    or t ~* '(^|\s)@[a-z0-9_.]{3,}'                                                   -- @handles
  );
$$;

create or replace function public.block_contact()
returns trigger language plpgsql as $$
declare c text;
begin
  foreach c in array tg_argv loop
    if public.contains_contact(to_jsonb(new) ->> c) then
      raise exception 'contact_details' using hint = 'For everyone''s privacy, phone numbers, emails, social handles and links stay off The Outpost.';
    end if;
  end loop;
  return new;
end $$;

drop trigger if exists block_contact on public.messages;
create trigger block_contact before insert or update of body on public.messages
  for each row execute function public.block_contact('body');
drop trigger if exists block_contact on public.profiles;
create trigger block_contact before insert or update of about on public.profiles
  for each row execute function public.block_contact('about');
drop trigger if exists block_contact on public.date_posts;
create trigger block_contact before insert or update of note, place on public.date_posts
  for each row execute function public.block_contact('note', 'place');
drop trigger if exists block_contact on public.validations;
create trigger block_contact before insert or update of body on public.validations
  for each row execute function public.block_contact('body');

-- ===== 2. Every new member photo is checked by AI (QR codes, handles, phone numbers, minors) =====
alter table public.profile_photos add column if not exists review text not null default 'pending';
alter table public.profile_photos add column if not exists review_notes text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'profile_photos_review_check') then
    alter table public.profile_photos add constraint profile_photos_review_check check (review in ('pending', 'ok', 'flagged'));
  end if;
end $$;
-- Photos that were already up before reviews existed count as reviewed
update public.profile_photos set review = 'ok' where review = 'pending' and created_at < now() - interval '1 minute';

-- Members can't mark their own photos as reviewed
create or replace function public.photo_review_lock()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(auth.role(), '') <> 'service_role' and not public.is_admin() then
    if tg_op = 'INSERT' then new.review := 'pending'; new.review_notes := null;
    else new.review := old.review; new.review_notes := old.review_notes; end if;
  end if;
  return new;
end $$;
drop trigger if exists photo_review_lock on public.profile_photos;
create trigger photo_review_lock before insert or update on public.profile_photos
  for each row execute function public.photo_review_lock();

-- Flagged photos are hidden from other members (owner and admin still see them)
drop policy if exists "see allowed photos" on public.profile_photos;
create policy "see allowed photos" on public.profile_photos for select
  using (public.can_see_photo(user_id, is_private) and (user_id = auth.uid() or public.is_admin() or review <> 'flagged'));
drop policy if exists "member photos read" on storage.objects;
create policy "member photos read" on storage.objects for select to authenticated
  using (bucket_id = 'member-photos' and exists (
    select 1 from public.profile_photos p where p.path = name and public.can_see_photo(p.user_id, p.is_private)
      and (p.user_id = auth.uid() or public.is_admin() or p.review <> 'flagged')));

-- ===== 3. Disappearing photos in Messenger =====
alter table public.messages add column if not exists photo_path text;
alter table public.messages add column if not exists viewed_at timestamptz;
alter table public.messages alter column body set default '';
alter table public.messages drop constraint if exists messages_body_check;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'messages_content_check') then
    alter table public.messages add constraint messages_content_check
      check (char_length(body) <= 2000 and (char_length(btrim(body)) >= 1 or photo_path is not null));
  end if;
end $$;

drop policy if exists "members send messages" on public.messages;
create policy "members send messages" on public.messages for insert
  with check (sender_id = auth.uid() and read_at is null and viewed_at is null
    and (photo_path is null or photo_path like auth.uid()::text || '/%')
    and public.can_message(recipient_id));

-- Opening a photo starts its 10-second timer; after that it is gone for both members
create or replace function public.open_photo(msg bigint)
returns timestamptz language sql security definer set search_path = public as $$
  update public.messages set viewed_at = coalesce(viewed_at, now())
  where id = msg and recipient_id = auth.uid() and photo_path is not null
  returning viewed_at;
$$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('message-photos', 'message-photos', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

drop policy if exists "message photos upload" on storage.objects;
create policy "message photos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'message-photos' and (storage.foldername(name))[1] = auth.uid()::text and public.is_approved());
drop policy if exists "message photos read" on storage.objects;
create policy "message photos read" on storage.objects for select to authenticated
  using (bucket_id = 'message-photos' and exists (
    select 1 from public.messages m where m.photo_path = name
      and m.recipient_id = auth.uid() and m.viewed_at is not null and m.viewed_at > now() - interval '15 seconds'));
drop policy if exists "message photos delete" on storage.objects;
create policy "message photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'message-photos' and (
    (storage.foldername(name))[1] = auth.uid()::text
    or exists (select 1 from public.messages m where m.photo_path = name and m.recipient_id = auth.uid() and m.viewed_at is not null)));

-- ===== 4. Voice and video calls (signaling only; audio/video goes directly between members) =====
create table if not exists public.call_signals (
  id bigint generated always as identity primary key,
  call_id uuid not null,
  sender_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  recipient_id uuid not null references auth.users(id) on delete cascade,
  kind text not null check (kind in ('offer', 'answer', 'ice', 'end', 'decline')),
  payload jsonb,
  created_at timestamptz not null default now()
);
create index if not exists call_signals_recipient on public.call_signals (recipient_id, created_at);
alter table public.call_signals enable row level security;
drop policy if exists "call parties read" on public.call_signals;
create policy "call parties read" on public.call_signals for select
  using (sender_id = auth.uid() or recipient_id = auth.uid());
drop policy if exists "members signal calls" on public.call_signals;
create policy "members signal calls" on public.call_signals for insert
  with check (sender_id = auth.uid() and public.can_message(recipient_id));

do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'call_signals') then
    alter publication supabase_realtime add table public.call_signals;
  end if;
end $$;

-- Admin can clear or remove flagged photos
drop policy if exists "admin manages photos" on public.profile_photos;
create policy "admin manages photos" on public.profile_photos for update using (public.is_admin()) with check (public.is_admin());
drop policy if exists "admin removes photos" on public.profile_photos;
create policy "admin removes photos" on public.profile_photos for delete using (public.is_admin());
drop policy if exists "admin removes member photo files" on storage.objects;
create policy "admin removes member photo files" on storage.objects for delete to authenticated
  using (bucket_id = 'member-photos' and public.is_admin());
