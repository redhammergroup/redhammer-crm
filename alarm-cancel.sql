-- RETIRED: this cancelled queued ntfy alarms. The CRM's own notifications replaced it (notifications-setup.sql), and ntfy-off.sql
-- turns it off. Don't run this again unless you want ntfy back.
-- Red Hammer CRM: cancel a queued "Appointment in 1 hour" phone alarm when it's no longer right:
-- the appointment time is changed or cleared, the job is marked dead, or the job is deleted.
-- The app saves each scheduled alarm's id as data.alarmMsg (and its topic as data.alarmTopic);
-- this asks the alert service (ntfy) to drop that queued alarm. The app then queues one for the new time.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.

create extension if not exists pg_net;

create or replace function public.cancel_stale_alarm()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  o jsonb := old.data;
  topic text;
begin
  -- only an alarm that was queued for the old time and hasn't gone off yet
  if coalesce(o->>'alarmMsg', '') <> '' and (o->'alarmFor') is not distinct from (o->'appointmentAt')
     and (o->>'alarmFor') ~ '^[0-9]+$'
     and (o->>'alarmFor')::bigint - 3600000 > (extract(epoch from now()) * 1000)::bigint
     and (tg_op = 'DELETE'
          or (new.data->'appointmentAt') is distinct from (o->'appointmentAt')
          or (new.lost and not old.lost)) then
    topic := coalesce(nullif(o->>'alarmTopic', ''), (select data->>'notifyTopic' from public.settings where id = 1));
    if topic is not null then
      perform net.http_delete(url := 'https://ntfy.sh/' || topic || '/' || (o->>'alarmMsg'));
    end if;
    -- forget the cancelled alarm, so the app queues a fresh one if the job comes back or gets a new time
    if tg_op = 'UPDATE' then
      new.data := new.data - 'alarmMsg' - 'alarmTopic' || jsonb_build_object('alarmFor', null);
    end if;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
exception when others then
  return case when tg_op = 'DELETE' then old else new end; -- never block a save over an alarm
end;
$$;
revoke all on function public.cancel_stale_alarm() from public, anon, authenticated;

-- "zz_" so it runs after the employee permission check (triggers run in name order)
drop trigger if exists cancel_stale_alarm on public.jobs;
drop trigger if exists zz_cancel_stale_alarm on public.jobs;
create trigger zz_cancel_stale_alarm
  before update or delete on public.jobs
  for each row execute function public.cancel_stale_alarm();
