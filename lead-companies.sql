-- Red Hammer CRM: lead company logins and the New Leads inbox.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Then run lead-alerts.sql again so new-lead alerts say "New Leads".
--
-- A lead company can only send leads into the New Leads inbox (jobs.trade = 'inbox') and see a short
-- status list of the leads it sent: name, address, phone, face note, and whether Gabriel assigned it.
-- It never reads the jobs table itself, so prices, notes, payments and files stay private.

create table if not exists public.lead_companies (
  id text primary key,
  email text not null unique,
  name text not null,
  active boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.lead_companies enable row level security;
-- leads from this company drop into New Leads already belonging to this salesman (empty = Gabriel)
alter table public.lead_companies add column if not exists rep_email text;
-- no fixed salesman: send each lead to whoever is closest (lead-routing.sql, the route-lead function)
alter table public.lead_companies add column if not exists auto_route boolean not null default true;

drop policy if exists "owner full access" on public.lead_companies;
create policy "owner full access" on public.lead_companies
  for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "company reads own row" on public.lead_companies;
create policy "company reads own row" on public.lead_companies
  for select to authenticated using (lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')));
grant select, insert, update, delete on public.lead_companies to authenticated;

-- The signed-in lead company's id (null for anyone else, or if its login is turned off).
create or replace function public.my_lead_co()
returns text language sql stable security definer set search_path = public as $$
  select id from public.lead_companies
  where lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')) and active
  limit 1;
$$;
grant execute on function public.my_lead_co() to authenticated;

-- Send a lead. Only these fields are taken; it always lands in the inbox, tagged with the company.
create or replace function public.submit_lead(lead jsonb)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  co public.lead_companies;
  jid text := 'lc' || replace(gen_random_uuid()::text, '-', '');
  now_ms bigint := (extract(epoch from now()) * 1000)::bigint;
  nm text := left(trim(coalesce(lead->>'name', '')), 120);
  ph text := left(trim(coalesce(lead->>'phone', '')), 40);
  note text := left(trim(coalesce(lead->>'note', '')), 2000);
  appt bigint := case when (lead->>'appointmentAt') ~ '^[0-9]{12,14}$' then (lead->>'appointmentAt')::bigint end;
  d jsonb;
begin
  select * into co from public.lead_companies where id = public.my_lead_co();
  if co.id is null then raise exception 'This login can''t send leads. Ask Gabriel to turn it on.'; end if;
  if nm = '' then raise exception 'Add the homeowner''s name'; end if;
  if ph = '' then raise exception 'Add a phone number'; end if;

  d := jsonb_build_object(
    'id', jid, 'trade', 'inbox', 'stage', 'New', 'stagesV2', true,
    'name', nm, 'phone', ph,
    'email', left(trim(coalesce(lead->>'email', '')), 120),
    'address', left(trim(coalesce(lead->>'address', '')), 200),
    'faceNote', left(trim(coalesce(lead->>'faceNote', '')), 120),
    'wants', case when lead->>'wants' in ('roofing', 'other') then lead->>'wants' else '' end,
    'appointmentAt', appt, 'alarmFor', null,
    'source', co.name, 'sourceOther', '', 'leadCo', co.id, 'submittedBy', co.name,
    'partnerId', '', 'splitPct', null, 'splitBasis', '', 'contract', null, 'carrier', '', 'claimNo', '', 'jobType', '',
    'lost', false, 'lostReason', '', 'lostAt', null, 'ownerEmail', lower(coalesce(co.rep_email, '')),
    'routePending', coalesce(co.rep_email, '') = '' and coalesce(co.auto_route, true),
    'createdAt', now_ms, 'updatedAt', now_ms, 'lastContact', null, 'closedAt', null, 'driveFolderId', null,
    'notes', jsonb_build_array(jsonb_build_object('id', jid || 'n', 't', now_ms, 'kind', 'note',
      'text', 'Sent by ' || co.name || case when note <> '' then E'\n' || note else '' end, 'by', co.name, 'byEmail', lower(co.email))),
    'expenses', '[]'::jsonb, 'payments', '[]'::jsonb, 'docs', '[]'::jsonb);

  insert into public.jobs (id, trade, stage, lost, partner_id, data) values (jid, 'inbox', 'New', false, null, d);
  return jid;
end;
$$;
revoke all on function public.submit_lead(jsonb) from public, anon;
grant execute on function public.submit_lead(jsonb) to authenticated;

-- What a lead company sees about the leads it sent. Nothing else from the job leaves the database.
create or replace function public.my_sent_leads()
returns table (id text, name text, address text, phone text, face_note text, appointment_at bigint,
               sent_at bigint, status text, reason text, assigned_at bigint)
language sql
stable
security definer
set search_path = public
as $$
  select j.id, j.data->>'name', j.data->>'address', j.data->>'phone', j.data->>'faceNote',
    case when (j.data->>'appointmentAt') ~ '^[0-9]+$' then (j.data->>'appointmentAt')::bigint end,
    coalesce(case when (j.data->>'createdAt') ~ '^[0-9]+$' then (j.data->>'createdAt')::bigint end,
             (extract(epoch from j.created_at) * 1000)::bigint),
    case when j.lost and j.trade = 'inbox' then 'rejected'
         when j.trade <> 'inbox' or coalesce(j.data->>'ownerEmail', '') <> '' then 'assigned' else 'new' end,
    case when j.trade = 'inbox' and j.lost then j.data->>'lostReason' end,
    case when (j.data->>'assignedAt') ~ '^[0-9]+$' then (j.data->>'assignedAt')::bigint end
  from public.jobs j
  where public.my_lead_co() is not null and j.data->>'leadCo' = public.my_lead_co()
  order by j.created_at desc
  limit 500;
$$;
revoke all on function public.my_sent_leads() from public, anon;
grant execute on function public.my_sent_leads() to authenticated;
