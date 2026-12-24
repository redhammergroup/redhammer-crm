-- RETIRED: this sent new-lead alerts through ntfy. The CRM's own notifications replaced it (notifications-setup.sql), and ntfy-off.sql
-- turns it off. Don't run this again unless you want ntfy back.
-- Red Hammer CRM: push alert to Gabriel's phone for every new lead, no matter who adds it
-- (salesmen, employees, Tony or another partner). Leads Gabriel adds himself don't alert him.
-- Sent by the database itself, so it works even when nobody has the app open.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.

create extension if not exists pg_net;

create or replace function public.alert_new_lead()
returns trigger
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  d jsonb := new.data;
  topic text := (select data->>'notifyTopic' from public.settings where id = 1);
  by_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
  who text;
  board text := case new.trade when 'roofing' then 'Roofing' when 'inbox' then 'New Leads' else 'Retail' end;
  src text := case when d->>'source' = 'Other' then coalesce(nullif(trim(d->>'sourceOther'), ''), 'Other') else d->>'source' end;
begin
  if topic is null or public.is_owner() then return null; end if;

  who := coalesce(
    (select nullif(name, '') from public.employees where lower(email) = by_email limit 1),
    (select nullif(name, '') from public.partner_accounts where lower(email) = by_email limit 1),
    nullif(d->>'submittedBy', ''),
    nullif(by_email, ''),
    'someone');

  perform net.http_post(
    url := 'https://ntfy.sh',
    body := jsonb_build_object(
      'topic', topic,
      'title', 'New lead from ' || who || ': ' || coalesce(nullif(d->>'name', ''), 'customer'),
      'message', concat_ws(E'\n',
        board || ' · ' || new.stage,
        case when (d->>'appointmentAt') ~ '^[0-9]+$' then 'Appointment ' ||
          to_char(to_timestamp((d->>'appointmentAt')::bigint / 1000.0) at time zone 'America/Chicago', 'Dy Mon FMDD, FMHH12:MI AM') end,
        nullif(d->>'address', ''), nullif(d->>'phone', ''),
        case when src is not null then 'Source: ' || src end),
      'priority', 4, 'tags', jsonb_build_array('house'),
      'click', 'https://redhammergroup.github.io/redhammer-crm/'));
  return null;
exception when others then
  return null; -- an alert problem must never stop a lead from saving
end;
$$;
revoke all on function public.alert_new_lead() from public, anon, authenticated;

drop trigger if exists alert_new_lead on public.jobs;
create trigger alert_new_lead
  after insert on public.jobs
  for each row execute function public.alert_new_lead();
