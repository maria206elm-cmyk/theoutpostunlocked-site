alter table public.date_posts add column if not exists place text check (place is null or char_length(place) <= 80);
