-- Partner auto-approval. trusted = the admin approved this business herself; review_notes = why it is waiting (admin only).
begin;
alter table public.partners add column if not exists trusted boolean not null default false;
alter table public.partners add column if not exists review_notes text;
create or replace function public.partner_me()
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(p) - 'review_notes' - 'trusted' from public.partners p where p.id = auth.uid();
$$;
create or replace function public.partner_save(p_name text, p_kind text, p_city text, p_state text, p_website text, p_contact text, p_about text, p_perk text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from auth.users u where u.id = auth.uid() and u.email_confirmed_at is not null) then raise exception 'not_allowed'; end if;
  if exists (select 1 from public.applications a where a.id = auth.uid()) then raise exception 'member_account'; end if;
  if exists (select 1 from public.partners p where p.id = auth.uid() and p.status in ('suspended', 'declined')) then raise exception 'not_allowed'; end if;
  insert into public.partners as p (id, name, kind, city, state, website, contact_name, about, perk)
    values (auth.uid(), btrim(p_name), p_kind, btrim(p_city), btrim(p_state), nullif(btrim(p_website), ''), btrim(p_contact), btrim(p_about), nullif(btrim(p_perk), ''))
  on conflict (id) do update set name = excluded.name, kind = excluded.kind, city = excluded.city, state = excluded.state, website = excluded.website,
    contact_name = excluded.contact_name, about = excluded.about, perk = excluded.perk, review_notes = null,
    -- A new name or website has to earn trust again; any change members can see goes back through the check
    trusted = p.trusted and p.name is not distinct from excluded.name and p.website is not distinct from excluded.website,
    status = case when (p.name, p.website, p.about, p.perk, p.city, p.state) is distinct from (excluded.name, excluded.website, excluded.about, excluded.perk, excluded.city, excluded.state) then 'pending' else p.status end;
end $$;
drop function if exists public.partner_admin_list();
create function public.partner_admin_list()
returns table (id uuid, email text, name text, kind text, city text, state text, website text, contact_name text, about text, perk text, status text, free_until date, review_notes text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, p.name, p.kind, p.city, p.state, p.website, p.contact_name, p.about, p.perk, p.status, p.free_until, p.review_notes, p.created_at
  from public.partners p join auth.users u on u.id = p.id where public.is_admin() order by (p.status = 'pending') desc, p.created_at desc;
$$;
revoke all on function public.partner_admin_list() from public, anon;
grant execute on function public.partner_admin_list() to authenticated, service_role;
create or replace function public.partner_set_status(p_id uuid, p_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'not_allowed'; end if;
  update public.partners set status = p_status, trusted = p_status = 'approved', review_notes = null,
    free_until = case when p_status = 'approved' and free_until is null then (current_date + interval '6 months')::date else free_until end where id = p_id;
end $$;
commit;
