-- Location is now City + State (+ optional ZIP). The "country" / "country2" columns hold the state.
alter table public.profiles add column if not exists zip text;

-- A published validation now earns its writer 3 credits.
create or replace function public.validation_credit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'published' and (tg_op = 'INSERT' or old.status is distinct from 'published') then
    perform public.add_credits(new.author_id, 3, 'validation_published', new.id);
  end if;
  return new;
end $$;
