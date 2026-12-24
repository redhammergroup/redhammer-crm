-- Red Hammer CRM: turn off the old ntfy alerts. The CRM's own notifications (notifications-setup.sql,
-- the push-send function) now send everything ntfy did: appointment alarms, reminders, new leads,
-- delete requests, partner bookings and estimate views.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.

-- the 5-minute ntfy alarm run (alarms-cron.sql)
select cron.unschedule('rh-alarms') where exists (select 1 from cron.job where jobname = 'rh-alarms');
-- the ntfy new-lead alert (lead-alerts.sql) and the ntfy alarm canceller (alarm-cancel.sql)
drop trigger if exists alert_new_lead on public.jobs;
drop trigger if exists zz_cancel_stale_alarm on public.jobs;
