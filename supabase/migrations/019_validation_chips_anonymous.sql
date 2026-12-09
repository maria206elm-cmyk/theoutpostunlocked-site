-- Validations: tap-to-choose phrases (chips) with an optional note, and fully anonymous.
-- No one but the admin can see who wrote a validation (not even the member it's about).

alter table public.validations add column if not exists tags text[] not null default '{}';

alter table public.validations drop constraint if exists validations_body_check;
alter table public.validations drop constraint if exists validations_body_or_tags;
alter table public.validations add constraint validations_body_or_tags check (
  char_length(body) <= 1000
  and (char_length(body) >= 10 or (char_length(body) = 0 and cardinality(tags) > 0))
);

alter table public.validations drop constraint if exists validations_tags_allowed;
alter table public.validations add constraint validations_tags_allowed check (
  tags <@ array['Respectful of boundaries', 'Great hosts', 'Fun from the first drink', 'Classy and polished',
    'Communicates clearly', 'Felt completely safe', 'We''d meet them again']::text[]
);

-- Hide the writer: members can no longer read author_id / author_username directly.
revoke select on public.validations from anon, authenticated;
grant select (id, about_id, body, tags, status, created_at, updated_at) on public.validations to authenticated;

-- Validations on a profile, without the writer. "mine" tells the writer which one is theirs.
create or replace function public.validations_for(p_about uuid)
returns table (id uuid, body text, tags text[], status text, created_at timestamptz, mine boolean)
language sql stable security definer set search_path = public as $$
  select v.id, v.body, v.tags, v.status, v.created_at, v.author_id = auth.uid()
  from public.validations v
  where v.about_id = p_about
    and (v.author_id = auth.uid() or v.about_id = auth.uid() or public.is_admin()
      or (v.status = 'published' and public.is_approved()))
  order by v.created_at desc;
$$;
revoke all on function public.validations_for(uuid) from public, anon;
grant execute on function public.validations_for(uuid) to authenticated;

-- Changing the chips sends it back for approval, same as changing the words; the profile owner can't change either.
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
    if new.body is distinct from old.body or new.tags is distinct from old.tags then new.status := 'pending'; else new.status := old.status; end if;
  elsif auth.uid() = old.about_id then
    new.body := old.body; new.tags := old.tags;
    if new.status not in ('published', 'hidden') then new.status := old.status; end if;
  end if;
  new.updated_at := now();
  return new;
end $$;
