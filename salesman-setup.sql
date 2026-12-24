-- Red Hammer CRM: salesman logins only see their own pipeline.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Needs employees-setup.sql and employee-guard.sql to have been run first (they have).
--
-- A job belongs to a salesman when its data.ownerEmail is their login email.
-- Employees with the "own" checkbox (the Salesman quick set) can only read, add, change
-- and upload files on jobs they own. Everyone else works exactly as before.

create or replace function public.my_email()
returns text language sql stable as $$
  select lower(coalesce(auth.jwt() ->> 'email', ''));
$$;

-- A New Leads job assigned to someone is on their screen too (they put it on a board).
create or replace function public.emp_sees_job(job_trade text, job_data jsonb)
returns boolean language sql stable security definer set search_path = public as $$
  select (public.emp_can('b_' || job_trade)
          or (job_trade = 'inbox' and public.my_email() <> '' and lower(coalesce(job_data ->> 'ownerEmail', '')) = public.my_email()))
     and (not public.emp_can('own') or lower(coalesce(job_data ->> 'ownerEmail', '')) = public.my_email());
$$;
grant execute on function public.my_email() to authenticated;
grant execute on function public.emp_sees_job(text, jsonb) to authenticated;

-- Jobs
drop policy if exists "employee reads boards" on public.jobs;
create policy "employee reads boards" on public.jobs
  for select to authenticated using (public.emp_sees_job(trade, data));
drop policy if exists "employee adds leads" on public.jobs;
create policy "employee adds leads" on public.jobs
  for insert to authenticated with check (public.emp_sees_job(trade, data) and public.emp_can('addLeads'));
drop policy if exists "employee updates jobs" on public.jobs;
create policy "employee updates jobs" on public.jobs
  for update to authenticated
  using (public.emp_sees_job(trade, data) and (public.emp_can('edit') or public.emp_can('expenses') or public.emp_can('payments') or public.emp_can('files') or public.emp_can('assign')))
  -- handing a lead to someone else takes it off a salesman's own screen, so "assign" may save it anyway
  with check (public.emp_sees_job(trade, data) or public.emp_can('assign'));
drop policy if exists "employee deletes jobs" on public.jobs;
create policy "employee deletes jobs" on public.jobs
  for delete to authenticated using (public.emp_sees_job(trade, data) and public.emp_can('delete'));

-- Files
drop policy if exists "employee reads files" on storage.objects;
create policy "employee reads files" on storage.objects
  for select to authenticated using (bucket_id = 'files' and exists (
    select 1 from public.jobs j where j.id = split_part(storage.objects.name, '/', 1) and public.emp_sees_job(j.trade, j.data)));
drop policy if exists "employee uploads files" on storage.objects;
create policy "employee uploads files" on storage.objects
  for insert to authenticated with check (bucket_id = 'files' and exists (
    select 1 from public.jobs j where j.id = split_part(storage.objects.name, '/', 1) and public.emp_sees_job(j.trade, j.data)
      and (public.emp_can('expenses') or public.emp_can('payments') or public.emp_can('files'))));
drop policy if exists "employee deletes files" on storage.objects;
create policy "employee deletes files" on storage.objects
  for delete to authenticated using (bucket_id = 'files' and public.emp_can('delete') and exists (
    select 1 from public.jobs j where j.id = split_part(storage.objects.name, '/', 1) and public.emp_sees_job(j.trade, j.data)));

-- Each salesman's commission, set by Gabriel: a percent of profit (contract minus expenses) or of the contract price.
alter table public.employees add column if not exists commission_pct numeric;
alter table public.employees add column if not exists commission_basis text not null default 'profit';

-- People a lead can be given to (salesmen), for the owner and anyone with "Assign or reassign leads".
create or replace function public.assignable_people()
returns table (email text, name text) language sql stable security definer set search_path = public as $$
  select lower(e.email), coalesce(nullif(e.name, ''), e.email) from public.employees e
  where e.active and coalesce((e.perms ->> 'own')::boolean, false) and (public.is_owner() or public.emp_can('assign'))
  order by 2;
$$;
grant execute on function public.assignable_people() to authenticated;

-- Hand a lead to someone (or back to Gabriel with ''). For employees with "Assign or reassign leads":
-- a plain update can't do it, because a salesman can't see the lead once it's someone else's, and
-- the database refuses an update whose result the person can't see. This checks the same rules itself.
create or replace function public.assign_lead(p_job text, p_email text)
returns void language plpgsql security definer set search_path = public as $$
declare
  j record;
  who text := lower(trim(coalesce(p_email, '')));
  me text := public.my_email();
  now_ms bigint := (extract(epoch from now()) * 1000)::bigint;
  txt text;
begin
  if not (public.is_owner() or public.emp_can('assign')) then
    raise exception 'You need Assign or reassign leads access to change who a lead belongs to';
  end if;
  select id, trade, data into j from public.jobs where id = p_job for update;
  if j.id is null then raise exception 'That lead was deleted'; end if;
  if not public.is_owner() and not public.emp_sees_job(j.trade, j.data) then raise exception 'You can''t see that lead'; end if;
  if who <> '' and not exists (select 1 from public.employees e where lower(e.email) = who and e.active) then
    raise exception 'That person isn''t an active employee';
  end if;
  if lower(coalesce(j.data->>'ownerEmail', '')) = who then return; end if;
  txt := case when who = '' then 'Taken back by Gabriel (no salesman)'
              else 'Given to ' || coalesce((select nullif(name, '') from public.employees where lower(email) = who limit 1), who) end
      || case when not public.is_owner() then ' by ' || coalesce((select nullif(name, '') from public.employees where lower(email) = me limit 1), me) else '' end;
  update public.jobs set
    data = jsonb_set(data, '{ownerEmail}', to_jsonb(who))
           || jsonb_build_object('updatedAt', now_ms,
                'notes', coalesce(data->'notes', '[]'::jsonb) || jsonb_build_array(jsonb_build_object(
                  'id', 'as' || replace(gen_random_uuid()::text, '-', ''), 't', now_ms, 'kind', 'system', 'text', txt,
                  'by', case when public.is_owner() then 'Gabriel' else coalesce((select nullif(name, '') from public.employees where lower(email) = me limit 1), me) end,
                  'byEmail', me))),
    updated_at = now()
  where id = p_job;
end;
$$;
revoke all on function public.assign_lead(text, text) from public, anon;
grant execute on function public.assign_lead(text, text) to authenticated;

-- The job guard (what each checkbox lets an employee change) now lives in delete-requests.sql.
