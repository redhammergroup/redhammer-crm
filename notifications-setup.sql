-- Red Hammer CRM: notifications from the CRM app itself (web push), and each salesman's appointments
-- on his own Google Calendar.
-- Deploy the push-send Edge Function first, then paste this into Supabase > SQL Editor > New snippet and Run.
-- Safe to run again. Needs setup.sql, employees-setup.sql, salesman-setup.sql and gcal-sync.sql (they have been run).
--
-- Who gets what (on every phone where they tapped "Turn on notifications" in the CRM):
--   salesman on the lead  appointment in 1 hour; a lead assigned to him; an appointment someone else set on his lead
--   whoever it's for      a reminder (and right away, when someone else set it for them)
--   Gabriel               on his own leads (no salesman): appointment in 1 hour, new leads, appointments set by others;
--                         and every delete request
--   a partner (Tony)      appointment in 1 hour on the jobs tagged to him
--   Gabriel + salesman    a customer opening an estimate link (sent by the estimate-view function)
-- These replace the ntfy alerts (ntfy-off.sql turns those off).

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- ---------- phones and settings ----------
create table if not exists public.push_subs (
  endpoint text primary key,
  email text not null,
  p256dh text not null,
  auth text not null,
  device text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  last_ok timestamptz
);
create index if not exists push_subs_email on public.push_subs (lower(email));

-- The app's push keys are made by the push-send function on its first run.
create table if not exists public.push_config (
  id int primary key default 1 check (id = 1),
  secret text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  fn_url text not null default 'https://muffdeytxkeinsvjikar.supabase.co/functions/v1/push-send',
  vapid_public text,
  vapid_private text,
  last_run timestamptz,
  last_error text
);
insert into public.push_config (id) values (1) on conflict (id) do nothing;

create table if not exists public.push_outbox (
  id bigserial primary key,
  email text not null,
  title text not null,
  body text,
  url text,
  tag text,
  ttl int not null default 3600,
  urgent boolean not null default false,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  result text
);

-- App logins never touch these tables directly; the functions below do it for them.
alter table public.push_subs enable row level security;
alter table public.push_config enable row level security;
alter table public.push_outbox enable row level security;
revoke all on public.push_subs, public.push_config, public.push_outbox from anon, authenticated;

create or replace function public.push_kick()
returns void language plpgsql security definer set search_path = public, extensions as $$
declare c record;
begin
  select secret, fn_url into c from public.push_config where id = 1;
  if c is null then return; end if;
  perform net.http_post(url := c.fn_url, body := '{}'::jsonb,
    headers := jsonb_build_object('content-type', 'application/json', 'x-push-secret', c.secret),
    timeout_milliseconds := 60000);
end;
$$;
revoke all on function public.push_kick() from public, anon, authenticated;

-- Queues one notification. kick = false when a batch is queued and sent together afterwards.
create or replace function public.push_to(who text, title text, body text, job_id text default null,
                                          tag text default null, urgent boolean default false, kick boolean default true)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(trim(who), '') = '' then return; end if;
  insert into public.push_outbox (email, title, body, url, tag, urgent, ttl)
  values (lower(trim(who)), left(title, 120), left(coalesce(body, ''), 400),
          'https://redhammergroup.github.io/redhammer-crm/' || case when job_id is not null then '?job=' || job_id else '' end,
          tag, urgent, case when urgent then 3600 else 86400 end);
  if kick then perform public.push_kick(); end if;
end;
$$;
revoke all on function public.push_to(text, text, text, text, text, boolean, boolean) from public, anon, authenticated;

-- For the app: the key a phone needs to sign up, saving/removing this phone, and a test.
create or replace function public.push_public_key()
returns text language sql stable security definer set search_path = public as $$
  select vapid_public from public.push_config where id = 1;
$$;
create or replace function public.push_wake()
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(auth.jwt() ->> 'email', '') = '' then return; end if;
  perform public.push_kick();
end;
$$;
-- (inputs are p_ names so they never clash with the columns or with auth.jwt())
drop function if exists public.push_subscribe(text, text, text, text);
create or replace function public.push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_device text default null)
returns void language plpgsql security definer set search_path = public as $$
declare me text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if me = '' then raise exception 'Sign in first'; end if;
  if p_endpoint !~ '^https://' then raise exception 'That is not a push address'; end if;
  insert into public.push_subs as s (endpoint, email, p256dh, auth, device, updated_at)
  values (p_endpoint, me, p_p256dh, p_auth, left(p_device, 200), now())
  on conflict (endpoint) do update set email = excluded.email, p256dh = excluded.p256dh, auth = excluded.auth,
    device = excluded.device, updated_at = now(); -- the same phone signed in as someone else now belongs to them
end;
$$;
drop function if exists public.push_unsubscribe(text);
create or replace function public.push_unsubscribe(p_endpoint text)
returns void language sql security definer set search_path = public as $$
  delete from public.push_subs where endpoint = p_endpoint
    and lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''));
$$;
create or replace function public.push_test()
returns void language plpgsql security definer set search_path = public as $$
declare me text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if me = '' then raise exception 'Sign in first'; end if;
  perform public.push_to(me, 'Red Hammer test', 'Notifications are working on this phone.', null, 'test', true);
end;
$$;
-- For Gabriel's employee list: how many phones each login has turned on (and when one last got something)
create or replace function public.push_phones()
returns table (email text, phones int, last_ok timestamptz) language sql stable security definer set search_path = public as $$
  select lower(s.email), count(*)::int, max(s.last_ok) from public.push_subs s
  where public.is_owner() group by lower(s.email);
$$;
grant execute on function public.push_phones() to authenticated;
grant execute on function public.push_public_key(), public.push_wake(), public.push_subscribe(text, text, text, text),
  public.push_unsubscribe(text), public.push_test() to authenticated;

-- ---------- what happens on a job ----------
create or replace function public.push_job_line(d jsonb, trade text, stage text)
returns text language sql immutable as $$
  select concat_ws(E'\n',
    case trade when 'roofing' then 'Roofing' when 'inbox' then 'New Leads' else 'Retail' end || ' · ' || stage,
    case when (d->>'appointmentAt') ~ '^[0-9]+$' then 'Appointment ' ||
      to_char(to_timestamp((d->>'appointmentAt')::bigint / 1000.0) at time zone 'America/Chicago', 'Dy Mon FMDD, FMHH12:MI AM') end,
    nullif(d->>'address', ''), nullif(d->>'phone', ''));
$$;

create or replace function public.push_job_events()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  owner text := 'redhammer.exteriors@gmail.com';
  by_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
  who text;
  d jsonb := new.data;
  o jsonb := case when tg_op = 'UPDATE' then old.data else '{}'::jsonb end;
  rep text := lower(coalesce(d->>'ownerEmail', ''));
  nm text := coalesce(nullif(d->>'name', ''), 'customer');
  r jsonb;
begin
  who := coalesce(
    case when by_email = owner then 'Gabriel' end,
    (select nullif(name, '') from public.employees where lower(email) = by_email limit 1),
    (select nullif(name, '') from public.partner_accounts where lower(email) = by_email limit 1),
    (select nullif(name, '') from public.lead_companies where lower(email) = by_email limit 1),
    nullif(d->>'submittedBy', ''), nullif(by_email, ''), 'Someone');

  if tg_op = 'INSERT' then
    -- a lead waiting to be routed: route-lead notifies whoever gets it
    if by_email <> owner and rep = '' and coalesce(d->>'routePending', '') <> 'true' then perform public.push_to(owner, 'New lead from ' || who || ': ' || nm, public.push_job_line(d, new.trade, new.stage), new.id, 'lead-' || new.id); end if;
    if rep <> '' and rep <> by_email then perform public.push_to(rep, 'New lead for you: ' || nm, public.push_job_line(d, new.trade, new.stage), new.id, 'lead-' || new.id); end if;
    return null;
  end if;

  -- a lead handed to a salesman
  if rep <> '' and rep is distinct from lower(coalesce(o->>'ownerEmail', '')) and rep <> by_email then
    perform public.push_to(rep, 'New lead for you: ' || nm, public.push_job_line(d, new.trade, new.stage), new.id, 'lead-' || new.id);
  end if;
  -- an appointment set or moved by someone else
  if (d->>'appointmentAt') ~ '^[0-9]+$' and (d->'appointmentAt') is distinct from (o->'appointmentAt')
     and (d->>'appointmentAt')::bigint > (extract(epoch from now()) * 1000)::bigint then
    if by_email <> owner and rep = '' then perform public.push_to(owner, 'Appointment set by ' || who || ': ' || nm, public.push_job_line(d, new.trade, new.stage), new.id, 'appt-' || new.id); end if;
    if rep <> '' and rep <> by_email and rep = lower(coalesce(o->>'ownerEmail', '')) then perform public.push_to(rep, 'Appointment set: ' || nm, public.push_job_line(d, new.trade, new.stage), new.id, 'appt-' || new.id); end if;
  end if;
  -- a reminder someone set for someone else: tell them now (the alarm comes at the time)
  if jsonb_typeof(d->'reminders') = 'array' then
    for r in select value from jsonb_array_elements(d->'reminders') loop
      if lower(coalesce(r->>'for', '')) not in ('', by_email) and coalesce((r->>'done')::boolean, false) = false
         and not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(o->'reminders') = 'array' then o->'reminders' else '[]'::jsonb end) x
                         where x->>'id' = r->>'id') then
        perform public.push_to(r->>'for', 'New reminder from ' || who || ': ' || nm,
          concat_ws(E'\n', coalesce(nullif(r->>'text', ''), 'Reach back out'),
            case when (r->>'at') ~ '^[0-9]+$' then to_char(to_timestamp((r->>'at')::bigint / 1000.0) at time zone 'America/Chicago', 'Dy Mon FMDD, FMHH12:MI AM') end),
          new.id, 'remset-' || coalesce(r->>'id', new.id));
      end if;
    end loop;
  end if;
  -- delete requests
  if d->'deleteRequest' is not null and jsonb_typeof(d->'deleteRequest') = 'object' and (o->'deleteRequest') is distinct from (d->'deleteRequest')
     and jsonb_typeof(o->'deleteRequest') is distinct from 'object' then
    perform public.push_to(owner, 'Delete request: ' || nm, coalesce(d->'deleteRequest'->>'by', who) || ' wants to delete this lead: ' || coalesce(d->'deleteRequest'->>'reason', ''), new.id, 'del-' || new.id);
  end if;
  if jsonb_typeof(d->'delRequests') = 'array' then
    for r in select value from jsonb_array_elements(d->'delRequests') loop
      if not coalesce(o->'delRequests', '[]'::jsonb) @> jsonb_build_array(r) then
        perform public.push_to(owner, 'Delete request: ' || nm, coalesce(r->>'by', who) || ' wants to delete ' || coalesce(r->>'label', 'something') || ': ' || coalesce(r->>'reason', ''), new.id, 'del-' || coalesce(r->>'id', new.id));
      end if;
    end loop;
  end if;
  return null;
exception when others then
  return null; -- a notification problem must never stop a save
end;
$$;
revoke all on function public.push_job_events() from public, anon, authenticated;

drop trigger if exists push_job_events on public.jobs;
create trigger push_job_events after insert or update on public.jobs
  for each row execute function public.push_job_events();

-- ---------- appointment alarms and reminders, every minute (so they land within a minute of the time) ----------
-- pushFor marks what was already sent.
create or replace function public.send_due_pushes()
returns int language plpgsql security definer set search_path = public as $$
declare
  owner text := 'redhammer.exteriors@gmail.com';
  now_ms bigint := (extract(epoch from now()) * 1000)::bigint;
  j record; d jsonb; r jsonb; rems jsonb; appt bigint; changed boolean; rep text; msg text; pe text; n int := 0;
begin
  for j in select id, trade, stage, partner_id, data from public.jobs where not lost for update skip locked loop
    d := j.data; changed := false; rep := lower(coalesce(d->>'ownerEmail', ''));

    if (d->>'appointmentAt') ~ '^[0-9]+$' then
      appt := (d->>'appointmentAt')::bigint;
      if now_ms >= appt - 3600000 and now_ms < appt and (d->>'pushFor') is distinct from (d->>'appointmentAt') then
        msg := concat_ws(E'\n', to_char(to_timestamp(appt / 1000.0) at time zone 'America/Chicago', 'FMHH12:MI AM'),
                         nullif(d->>'address', ''), nullif(d->>'phone', ''));
        if rep = '' then perform public.push_to(owner, 'Appointment in ' || greatest(1, round((appt - now_ms) / 60000.0)) || ' min: ' || coalesce(nullif(d->>'name', ''), 'customer'), msg, j.id, 'alarm-' || j.id, true, false); end if;
        if rep <> '' and rep <> owner then
          perform public.push_to(rep, 'Appointment in ' || greatest(1, round((appt - now_ms) / 60000.0)) || ' min: ' || coalesce(nullif(d->>'name', ''), 'customer'), msg, j.id, 'alarm-' || j.id, true, false);
        end if;
        -- the partner whose job it is (Tony's bookings)
        for pe in select lower(email) from public.partner_accounts where j.partner_id is not null and partner_id = j.partner_id loop
          perform public.push_to(pe, 'Appointment in ' || greatest(1, round((appt - now_ms) / 60000.0)) || ' min: ' || coalesce(nullif(d->>'name', ''), 'customer'), msg, j.id, 'alarm-' || j.id, true, false);
        end loop;
        d := jsonb_set(d, '{pushFor}', d->'appointmentAt'); changed := true; n := n + 1;
      end if;
    end if;

    if jsonb_typeof(d->'reminders') = 'array' then
      rems := '[]'::jsonb;
      for r in select value from jsonb_array_elements(d->'reminders') loop
        if coalesce((r->>'done')::boolean, false) = false and (r->>'at') ~ '^\d+$'
           and (r->>'at')::bigint <= now_ms and (r->>'at')::bigint > now_ms - 1800000
           and (r->>'pushFor') is distinct from (r->>'at') then
          perform public.push_to(coalesce(nullif(r->>'for', ''), nullif(r->>'by', ''), owner), 'Reminder: ' || coalesce(nullif(d->>'name', ''), 'customer'),
            concat_ws(E'\n', coalesce(nullif(r->>'text', ''), 'Reach back out'), nullif(d->>'phone', ''), nullif(d->>'address', '')),
            j.id, 'rem-' || coalesce(r->>'id', j.id), true, false);
          r := jsonb_set(r, '{pushFor}', r->'at'); changed := true; n := n + 1;
        end if;
        rems := rems || jsonb_build_array(r);
      end loop;
      if changed then d := jsonb_set(d, '{reminders}', rems); end if;
    end if;

    if changed then update public.jobs set data = d, updated_at = now() where id = j.id; end if;
  end loop;
  if n > 0 then perform public.push_kick(); end if;
  return n;
end;
$$;
revoke all on function public.send_due_pushes() from public, anon, authenticated;
select cron.schedule('rh-push', '* * * * *', $cron$select public.send_due_pushes()$cron$);

-- ---------- each salesman's appointments on his own Google Calendar ----------
-- The owner turns it on per employee in the CRM; the employee shares his Google Calendar with the
-- calendar robot (the service account) once. gcal-sync then keeps his calendar in step too.
alter table public.employees add column if not exists cal_on boolean not null default false;
alter table public.employees add column if not exists cal_id text;
alter table public.employees add column if not exists cal_error text;
alter table public.employees add column if not exists cal_ok_at timestamptz;
alter table public.gcal_config add column if not exists sa_email text;
alter table public.gcal_events add column if not exists cal text not null default '';  -- '' = Gabriel's calendar
alter table public.gcal_events drop constraint if exists gcal_events_pkey;
alter table public.gcal_events add primary key (job_id, cal);

-- the robot's address, to share a calendar with
create or replace function public.gcal_share_email()
returns text language sql stable security definer set search_path = public as $$
  select sa_email from public.gcal_config where id = 1;
$$;
grant execute on function public.gcal_share_email() to authenticated;

-- sync right away when a lead changes salesman, or a salesman's calendar is turned on or off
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

create or replace function public.gcal_employee_changed()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' or new.cal_on is distinct from old.cal_on or new.cal_id is distinct from old.cal_id or new.active is distinct from old.active then
    perform public.gcal_kick();
  end if;
  return null;
end;
$$;
drop trigger if exists gcal_employee_changed on public.employees;
create trigger gcal_employee_changed after update or delete on public.employees
  for each row execute function public.gcal_employee_changed();

-- first run of the push function: it makes the push keys
select public.push_kick();
select public.gcal_kick();

-- To check later:  select last_run, last_error, vapid_public is not null as keys_made from public.push_config;
--                  select email, title, result, created_at from public.push_outbox order by id desc limit 20;
