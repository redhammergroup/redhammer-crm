-- Red Hammer CRM: copy appointments to Google Calendar.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Needs the gcal-sync Edge Function deployed (supabase/functions/gcal-sync) with its two secrets set.
--
-- Whenever an appointment's time, customer name, address, phone or email changes, or the job is marked dead
-- or deleted, the database calls gcal-sync right away. A 10-minute check also catches anything missed.

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- One private settings row: the password the database uses to call the function, plus the last run's result.
create table if not exists public.gcal_config (
  id int primary key default 1 check (id = 1),
  secret text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  fn_url text not null default 'https://muffdeytxkeinsvjikar.supabase.co/functions/v1/gcal-sync',
  last_run timestamptz,
  last_error text
);
insert into public.gcal_config (id) values (1) on conflict (id) do nothing;

-- Which jobs are on the calendar and what was last sent, so only changes are sent again.
create table if not exists public.gcal_events (
  job_id text primary key,
  synced_key text not null,
  starts_at bigint not null,
  updated_at timestamptz not null default now()
);

-- App logins can't see either table (no policies), only the function and the database can.
alter table public.gcal_config enable row level security;
alter table public.gcal_events enable row level security;
revoke all on public.gcal_config, public.gcal_events from anon, authenticated;

create or replace function public.gcal_kick()
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare c record;
begin
  select secret, fn_url into c from public.gcal_config where id = 1;
  if c is null then return; end if;
  perform net.http_post(
    url := c.fn_url,
    body := '{}'::jsonb,
    headers := jsonb_build_object('content-type', 'application/json', 'x-sync-secret', c.secret),
    timeout_milliseconds := 60000);
end;
$$;
revoke all on function public.gcal_kick() from public, anon, authenticated;

create or replace function public.gcal_job_changed()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  o jsonb := case when tg_op = 'INSERT' then '{}'::jsonb else old.data end;
  n jsonb := case when tg_op = 'DELETE' then '{}'::jsonb else new.data end;
  ol boolean := case when tg_op = 'INSERT' then false else old.lost end;
  nl boolean := case when tg_op = 'DELETE' then false else new.lost end;
begin
  if coalesce(o->>'appointmentAt', n->>'appointmentAt') is null then return null; end if; -- no appointment either way
  if (o->'appointmentAt') is distinct from (n->'appointmentAt')
     or (o->'name') is distinct from (n->'name')
     or (o->'address') is distinct from (n->'address')
     or (o->'phone') is distinct from (n->'phone')
     or (o->'email') is distinct from (n->'email')
     or (o->'ownerEmail') is distinct from (n->'ownerEmail')
     or ol is distinct from nl
     or tg_op = 'DELETE' then
    perform public.gcal_kick();
  end if;
  return null;
end;
$$;

drop trigger if exists gcal_job_changed on public.jobs;
create trigger gcal_job_changed
  after insert or update or delete on public.jobs
  for each row execute function public.gcal_job_changed();

-- safety net every 10 minutes (also picks up stage or lead-source changes shown in the event notes)
select cron.schedule('rh-gcal', '*/10 * * * *', $cron$select public.gcal_kick()$cron$);

-- first sync now
select public.gcal_kick();

-- To check it later:  select last_run, last_error from public.gcal_config;
