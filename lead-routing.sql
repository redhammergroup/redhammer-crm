-- Red Hammer CRM: lead company leads go to the closest person automatically.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Needs lead-companies.sql, notifications-setup.sql and the route-lead Edge Function.
--
-- Each person who takes leads has a home base (Gabriel in Abilene, each salesman wherever he works
-- from). A lead company's lead (when the company is set to "Closest salesman (automatic)") is saved
-- with routePending; the route-lead function looks up its address and hands it to whoever's base is
-- nearest within max_miles. Too far from everyone, or an address it can't find: it goes to Gabriel.
-- Either way it stays in New Leads, and only the person who gets it is notified.

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Gabriel's base and the rules. Only the functions below read or change it.
create table if not exists public.route_config (
  id int primary key default 1 check (id = 1),
  secret text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  fn_url text not null default 'https://muffdeytxkeinsvjikar.supabase.co/functions/v1/route-lead',
  owner_base text,
  owner_lat double precision,
  owner_lng double precision,
  owner_status text,
  owner_on boolean not null default true,
  max_miles numeric not null default 150,
  last_run timestamptz,
  last_error text
);
insert into public.route_config (id) values (1) on conflict (id) do nothing;
alter table public.route_config enable row level security;
revoke all on public.route_config from anon, authenticated;

-- each salesman's base, set by Gabriel in Settings > Employees
alter table public.employees add column if not exists home_base text;
alter table public.employees add column if not exists home_lat double precision;
alter table public.employees add column if not exists home_lng double precision;
alter table public.employees add column if not exists home_status text;
alter table public.employees add column if not exists auto_leads boolean not null default false;

create or replace function public.route_kick()
returns void language plpgsql security definer set search_path = public, extensions as $$
declare c record;
begin
  select secret, fn_url into c from public.route_config where id = 1;
  if c is null then return; end if;
  perform net.http_post(url := c.fn_url, body := '{}'::jsonb,
    headers := jsonb_build_object('content-type', 'application/json', 'x-route-secret', c.secret),
    timeout_milliseconds := 60000);
end;
$$;
revoke all on function public.route_kick() from public, anon, authenticated;

-- Gabriel's routing settings, for the CRM's Settings page (never the secret)
create or replace function public.route_settings()
returns table (owner_base text, owner_status text, owner_on boolean, max_miles numeric, last_error text)
language sql stable security definer set search_path = public as $$
  select owner_base, owner_status, owner_on, max_miles, last_error from public.route_config where id = 1 and public.is_owner();
$$;
create or replace function public.save_route_settings(p_base text, p_on boolean, p_miles numeric)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'Only the owner can change lead routing'; end if;
  update public.route_config set
    owner_on = coalesce(p_on, true),
    max_miles = greatest(5, least(1000, coalesce(p_miles, 150))),
    owner_lat = case when owner_base is distinct from nullif(trim(p_base), '') then null else owner_lat end,
    owner_lng = case when owner_base is distinct from nullif(trim(p_base), '') then null else owner_lng end,
    owner_status = case when owner_base is distinct from nullif(trim(p_base), '')
                        then case when nullif(trim(p_base), '') is null then null else 'Looking it up…' end else owner_status end,
    owner_base = nullif(trim(p_base), '')
  where id = 1;
  perform public.route_kick();
end;
$$;
grant execute on function public.route_settings(), public.save_route_settings(text, boolean, numeric) to authenticated;

-- a salesman's base changed: look it up again
create or replace function public.employee_base_changed()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.home_base is distinct from old.home_base then
    new.home_lat := null; new.home_lng := null;
    new.home_status := case when nullif(trim(coalesce(new.home_base, '')), '') is null then null else 'Looking it up…' end;
    if new.home_status is not null then perform public.route_kick(); end if;
  end if;
  return new;
end;
$$;
drop trigger if exists employee_base_changed on public.employees;
create trigger employee_base_changed before insert or update on public.employees
  for each row execute function public.employee_base_changed();

-- a lead waiting to be routed: route it now
create or replace function public.route_new_lead()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform public.route_kick();
  return null;
exception when others then
  return null; -- the 2-minute run picks it up
end;
$$;
drop trigger if exists route_new_lead on public.jobs;
create trigger route_new_lead after insert on public.jobs
  for each row when ((new.data->>'routePending') = 'true') execute function public.route_new_lead();

-- safety net: anything still waiting goes out within a few minutes (to Gabriel if it can't be placed)
select cron.schedule('rh-route', '*/2 * * * *', $cron$select public.route_kick()$cron$);

select public.route_kick();

-- To check later:  select owner_base, owner_status, last_run, last_error from public.route_config;
--                  select name, home_base, home_status, auto_leads from public.employees;
