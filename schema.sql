-- PlantCare / Supabase schema
-- Run this once in the Supabase SQL editor (Dashboard -> SQL Editor -> New query).
-- It creates the per-user schema, row-level security, the photo storage bucket,
-- profile auto-creation, and the idempotent sync/mutation functions.

-- ---------------- profiles ----------------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default 'friend' check (char_length(display_name) between 1 and 30),
  snooze_minutes integer not null default 30 check (snooze_minutes between 1 and 1440),
  notify_enabled boolean not null default true,
  theme text not null default 'light' check (theme in ('light', 'dark')),
  hint_dismissed boolean not null default false,
  timezone text not null default 'UTC',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  insert into public.profiles (id, display_name, timezone)
  values (
    new.id,
    coalesce(nullif(new.raw_user_meta_data->>'name', ''), split_part(new.email, '@', 1), 'friend'),
    coalesce(nullif(new.raw_user_meta_data->>'timezone', ''), 'UTC')
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();

-- ---------------- plants ----------------
create table if not exists public.plants (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  species text,
  category text not null default 'indoor'
    check (category in ('indoor', 'outdoor', 'flowering', 'herbs', 'succulents', 'vegetables')),
  location text,
  planting_date date,
  notes text,
  photo_path text,
  photo_seed text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (num_nonnulls(photo_path, photo_seed) <= 1)
);

create unique index if not exists plants_id_user_key on public.plants (id, user_id);

-- ---------------- schedules ----------------
create table if not exists public.schedules (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  plant_id uuid not null,
  activity text not null check (activity in
    ('water', 'fertilize', 'prune', 'repot', 'pest', 'moisture', 'sunlight', 'clean', 'custom')),
  description text,
  notes text,
  start_at timestamptz not null,
  next_due_at timestamptz not null,
  recurrence_type text not null default 'weekly'
    check (recurrence_type in ('once', 'daily', 'weekly', 'monthly', 'days')),
  recurrence_interval integer not null default 1 check (recurrence_interval >= 1),
  notify boolean not null default true,
  status text not null default 'active' check (status in ('active', 'paused', 'expired')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (plant_id, user_id) references public.plants (id, user_id) on delete cascade
);

create unique index if not exists schedules_id_user_key on public.schedules (id, user_id);

-- ---------------- occurrences ----------------
create table if not exists public.occurrences (
  id uuid primary key default gen_random_uuid(),
  schedule_id uuid not null,
  plant_id uuid not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  activity text not null,
  description text,
  notes text,
  due_at timestamptz not null,
  status text not null default 'pending' check (status in ('pending', 'completed')),
  snoozed_until timestamptz,
  snooze_count integer not null default 0 check (snooze_count >= 0),
  snooze_alerted boolean not null default false,
  notified_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (schedule_id, user_id) references public.schedules (id, user_id) on delete cascade,
  foreign key (plant_id, user_id) references public.plants (id, user_id) on delete cascade,
  unique (schedule_id, due_at),
  check (status <> 'completed' or completed_at is not null)
);

-- ---------------- history ----------------
create table if not exists public.history (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  plant_id uuid not null,
  schedule_id uuid,
  activity text not null,
  scheduled_at timestamptz not null,
  completed_at timestamptz not null default now(),
  notes text,
  foreign key (plant_id, user_id) references public.plants (id, user_id) on delete cascade,
  foreign key (schedule_id) references public.schedules (id) on delete set null,
  unique (schedule_id, scheduled_at)
);

-- ---------------- chat ----------------
create table if not exists public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('user', 'bot')),
  text text not null,
  created_at timestamptz not null default now()
);

-- ---------------- indexes ----------------
create index if not exists plants_user_created_idx on public.plants (user_id, created_at desc);
create index if not exists schedules_user_next_idx on public.schedules (user_id, next_due_at) where status = 'active';
create index if not exists occurrences_user_due_idx on public.occurrences (user_id, due_at);
create index if not exists occurrences_pending_idx on public.occurrences (user_id, due_at) where status = 'pending';
create index if not exists history_user_completed_idx on public.history (user_id, completed_at desc);
create index if not exists chat_user_created_idx on public.chat_messages (user_id, created_at desc);

-- ---------------- table-level privileges ----------------
-- RLS policies filter rows but do not grant table access. The authenticated
-- role needs explicit privileges, otherwise every query returns
-- "permission denied for table ..." even with a valid session.
grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage on schema storage to authenticated;
grant select, insert, update, delete on all tables in schema storage to authenticated;

-- ---------------- updated_at triggers ----------------
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists plants_touch on public.plants;
create trigger plants_touch before update on public.plants
for each row execute function public.touch_updated_at();

drop trigger if exists schedules_touch on public.schedules;
create trigger schedules_touch before update on public.schedules
for each row execute function public.touch_updated_at();

drop trigger if exists occurrences_touch on public.occurrences;
create trigger occurrences_touch before update on public.occurrences
for each row execute function public.touch_updated_at();

-- ---------------- row-level security ----------------
alter table public.profiles enable row level security;
alter table public.plants enable row level security;
alter table public.schedules enable row level security;
alter table public.occurrences enable row level security;
alter table public.history enable row level security;
alter table public.chat_messages enable row level security;

drop policy if exists "profiles own" on public.profiles;
create policy "profiles own" on public.profiles
for all using (auth.uid() = id) with check (auth.uid() = id);

drop policy if exists "plants own" on public.plants;
create policy "plants own" on public.plants
for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "schedules own" on public.schedules;
create policy "schedules own" on public.schedules
for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "occurrences own" on public.occurrences;
create policy "occurrences own" on public.occurrences
for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "history own" on public.history;
create policy "history own" on public.history
for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists "chat own" on public.chat_messages;
create policy "chat own" on public.chat_messages
for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- ---------------- storage for plant photos ----------------
insert into storage.buckets (id, name, public)
values ('plant-photos', 'plant-photos', true)
on conflict (id) do update set public = true;

drop policy if exists "plant photos read" on storage.objects;
create policy "plant photos read" on storage.objects
for select using (bucket_id = 'plant-photos');

drop policy if exists "plant photos insert" on storage.objects;
create policy "plant photos insert" on storage.objects
for insert to authenticated
with check (
  bucket_id = 'plant-photos'
  and (storage.foldername(name))[1] = auth.uid()::text
);

drop policy if exists "plant photos update" on storage.objects;
create policy "plant photos update" on storage.objects
for update to authenticated
using (
  bucket_id = 'plant-photos'
  and (storage.foldername(name))[1] = auth.uid()::text
)
with check (
  bucket_id = 'plant-photos'
  and (storage.foldername(name))[1] = auth.uid()::text
);

drop policy if exists "plant photos delete" on storage.objects;
create policy "plant photos delete" on storage.objects
for delete to authenticated
using (
  bucket_id = 'plant-photos'
  and (storage.foldername(name))[1] = auth.uid()::text
);

-- ---------------- recurrence helper ----------------
-- p_tz preserves wall-clock time (important across DST). Monthly dates clamp to the
-- last valid day (Jan 31 + 1 month -> Feb 28/29).
create or replace function public.recurrence_next(
  p_at timestamptz,
  p_type text,
  p_interval integer,
  p_tz text
)
returns timestamptz
language plpgsql
immutable
as $$
declare
  local_ts timestamp := p_at at time zone coalesce(nullif(p_tz, ''), 'UTC');
  local_date date := local_ts::date;
  local_time time := local_ts::time;
  days integer := greatest(1, coalesce(p_interval, 1));
  offset_months integer;
  target_year integer;
  target_month integer;
  target_day integer;
  last_day integer;
  target_date date;
begin
  if p_type = 'once' then
    return null;
  elsif p_type in ('daily', 'days') then
    return (local_ts + make_interval(days => days)) at time zone coalesce(nullif(p_tz, ''), 'UTC');
  elsif p_type = 'weekly' then
    return (local_ts + make_interval(days => 7 * days)) at time zone coalesce(nullif(p_tz, ''), 'UTC');
  elsif p_type = 'monthly' then
    offset_months := (extract(month from local_date)::int - 1) + days;
    target_year := extract(year from local_date)::int + offset_months / 12;
    target_month := offset_months % 12 + 1;
    last_day := extract(day from (make_date(target_year, target_month, 1) + interval '1 month - 1 day'))::int;
    target_day := least(extract(day from local_date)::int, last_day);
    target_date := make_date(target_year, target_month, target_day);
    return ((target_date::timestamp + local_time) at time zone coalesce(nullif(p_tz, ''), 'UTC'));
  end if;
  return null;
end;
$$;

-- ---------------- idempotent sync ----------------
-- Materializes every overdue occurrence for active schedules and advances each
-- schedule to its next future occurrence. Safe to call repeatedly.
create or replace function public.sync_account(
  p_now timestamptz default now(),
  p_tz text default 'UTC'
)
returns void
language plpgsql
security invoker
as $$
declare
  s public.schedules;
  due timestamptz;
  next_due timestamptz;
  guard integer;
begin
  for s in select * from public.schedules
           where user_id = auth.uid() and status = 'active' and next_due_at is not null
  loop
    due := s.next_due_at;
    guard := 0;
    while due <= p_now and guard < 400 loop
      insert into public.occurrences (schedule_id, plant_id, user_id, activity, description, notes, due_at, status)
      values (s.id, s.plant_id, auth.uid(), s.activity, s.description, s.notes, due, 'pending')
      on conflict (schedule_id, due_at) do nothing;

      next_due := public.recurrence_next(due, s.recurrence_type, s.recurrence_interval, p_tz);
      if next_due is null then
        update public.schedules
           set status = 'expired', next_due_at = null, updated_at = now()
         where id = s.id and user_id = auth.uid();
        exit;
      end if;

      update public.schedules
         set next_due_at = next_due, updated_at = now()
       where id = s.id and user_id = auth.uid();

      due := next_due;
      guard := guard + 1;
    end loop;
  end loop;
end;
$$;

-- ---------------- task mutations ----------------
create or replace function public.complete_task(
  p_schedule_id uuid,
  p_due_at timestamptz,
  p_note text default null
)
returns void
language plpgsql
security invoker
as $$
begin
  insert into public.occurrences (schedule_id, plant_id, user_id, activity, description, notes, due_at, status, completed_at)
  select s.id, s.plant_id, auth.uid(), s.activity, s.description,
         coalesce(p_note, s.notes), p_due_at, 'completed', now()
  from public.schedules s
  where s.id = p_schedule_id and s.user_id = auth.uid()
  on conflict (schedule_id, due_at) do update
     set status = 'completed',
         completed_at = now(),
         notes = coalesce(p_note, public.occurrences.notes),
         updated_at = now();

  insert into public.history (user_id, plant_id, schedule_id, activity, scheduled_at, completed_at, notes)
  select s.user_id, s.plant_id, s.id, s.activity, p_due_at, now(), coalesce(p_note, s.notes)
  from public.schedules s
  where s.id = p_schedule_id and s.user_id = auth.uid()
  on conflict (schedule_id, scheduled_at) do nothing;
end;
$$;

create or replace function public.snooze_task(
  p_schedule_id uuid,
  p_due_at timestamptz,
  p_minutes integer
)
returns void
language plpgsql
security invoker
as $$
begin
  insert into public.occurrences (schedule_id, plant_id, user_id, activity, description, notes, due_at, status)
  select s.id, s.plant_id, auth.uid(), s.activity, s.description, s.notes, p_due_at, 'pending'
  from public.schedules s
  where s.id = p_schedule_id and s.user_id = auth.uid()
  on conflict (schedule_id, due_at) do nothing;

  update public.occurrences
     set snoozed_until = now() + make_interval(mins => greatest(1, coalesce(p_minutes, 30))),
         snooze_count = snooze_count + 1,
         snooze_alerted = false,
         updated_at = now()
   where schedule_id = p_schedule_id
     and due_at = p_due_at
     and status = 'pending';
end;
$$;

create or replace function public.reschedule_task(
  p_schedule_id uuid,
  p_old_due_at timestamptz,
  p_new_due_at timestamptz,
  p_shift boolean,
  p_next_due_at timestamptz default null
)
returns void
language plpgsql
security invoker
as $$
begin
  insert into public.occurrences (schedule_id, plant_id, user_id, activity, description, notes, due_at, status)
  select s.id, s.plant_id, auth.uid(), s.activity, s.description, s.notes, p_old_due_at, 'pending'
  from public.schedules s
  where s.id = p_schedule_id and s.user_id = auth.uid()
  on conflict (schedule_id, due_at) do nothing;

  update public.occurrences
     set due_at = p_new_due_at,
         snoozed_until = null,
         snooze_alerted = false,
         notified_at = null,
         updated_at = now()
   where schedule_id = p_schedule_id
     and due_at = p_old_due_at
     and status = 'pending';

  if p_shift and p_next_due_at is not null then
    update public.schedules
       set next_due_at = p_next_due_at, updated_at = now()
     where id = p_schedule_id and user_id = auth.uid();
  end if;
end;
$$;
