-- Member-hosted events wait for Mia's approval before members see them. Partner events keep their own check.
create or replace function public.member_event_pending()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.partners p where p.id = new.host_id) and not public.is_admin() then new.status := 'pending'; end if;
  return new;
end $$;
drop trigger if exists member_event_pending on public.events;
create trigger member_event_pending before insert on public.events for each row execute function public.member_event_pending();
