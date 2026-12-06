alter table public.applications add column if not exists auto_approved boolean not null default false;
-- Applicants can't pre-fill review fields when they sign up.
alter policy "own application insert" on public.applications
  with check (id = auth.uid() and status = 'pending' and id_status = 'not_started' and admin_note is null
    and photo_status = 'not_checked' and auto_approved = false and flags = '{}' and id_session_id is null and id_result is null and photo_result is null);
alter policy "New applicants can submit" on public.applications
  with check (is_fresh_signup((id)::text) and status = 'pending' and id_status = 'not_started' and admin_note is null
    and photo_status = 'not_checked' and auto_approved = false and flags = '{}' and id_session_id is null and id_result is null and photo_result is null);
