-- Red Hammer CRM: only the owner, or an employee with "Delete anything", can delete.
-- Everyone else sends a delete request the owner approves or denies in the CRM.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Needs salesman-setup.sql and estimator-setup.sql to have been run first (they have).
--
-- Covers leads (jobs delete policy, already there), files (storage delete policy, already there),
-- expenses, payments, documents, notes and subs on a job (the job guard below), and estimates
-- and estimate templates (policies below).

-- True when an item (by its "id") in the old list is missing from the new one.
create or replace function public.json_ids_removed(o jsonb, n jsonb)
returns boolean language sql immutable as $$
  select exists (
    select 1 from jsonb_array_elements(case when jsonb_typeof(o) = 'array' then o else '[]'::jsonb end) e
    where e ? 'id' and not exists (
      select 1 from jsonb_array_elements(case when jsonb_typeof(n) = 'array' then n else '[]'::jsonb end) f
      where f->>'id' = e->>'id'));
$$;

-- Job guard: same as salesman-setup.sql, plus delete rules and delete requests.
create or replace function public.guard_employee_job_update()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  o jsonb := old.data;
  d jsonb := new.data;
  own_keys text[] := array['contract','payments','expenses','docs','partnerPayouts','splitPct','splitBasis',
                           'notes','reminders','workDesc','updatedAt','alarmFor','stage','lost','trade','delRequests','ownerEmail'];
begin
  if public.is_owner() or public.my_emp_perms() is null then
    return new;
  end if;

  if new.id is distinct from old.id or new.partner_id is distinct from old.partner_id then
    raise exception 'Only the owner can change that';
  end if;
  -- who the lead belongs to: needs "Assign or reassign leads", and has to be an active employee (or nobody = Gabriel)
  if (d->'ownerEmail') is distinct from (o->'ownerEmail') then
    if not public.emp_can('assign') then
      raise exception 'You need Assign or reassign leads access to change who a lead belongs to';
    end if;
    if coalesce(d->>'ownerEmail', '') <> '' and not exists (select 1 from public.employees e
        where lower(e.email) = lower(d->>'ownerEmail') and e.active) then
      raise exception 'That person isn''t an active employee';
    end if;
  end if;
  if (d->'partnerPayouts') is distinct from (o->'partnerPayouts')
     or (d->'splitPct') is distinct from (o->'splitPct')
     or (d->'splitBasis') is distinct from (o->'splitBasis') then
    raise exception 'Only the owner can change partner splits or payouts';
  end if;
  -- a salesman's commission on this job (a different rate, payments to him) is Gabriel's to set
  if (d->'commPct') is distinct from (o->'commPct')
     or (d->'commBasis') is distinct from (o->'commBasis')
     or (d->'commPayouts') is distinct from (o->'commPayouts') then
    raise exception 'Only the owner can change commission';
  end if;

  -- deleting anything on the job needs "Delete anything"; otherwise they send a request
  if not public.emp_can('delete') and (
       public.json_ids_removed(o->'expenses', d->'expenses')
    or public.json_ids_removed(o->'payments', d->'payments')
    or public.json_ids_removed(o->'docs', d->'docs')
    or public.json_ids_removed(o->'notes', d->'notes')
    or public.json_ids_removed(o->'subs', d->'subs')) then
    raise exception 'You can''t delete that. Send Gabriel a delete request instead.';
  end if;

  -- delete requests: anyone who can open the job may add their own or cancel their own, never touch someone else's
  if (d->'delRequests') is distinct from (o->'delRequests') then
    if exists (select 1 from jsonb_array_elements(case when jsonb_typeof(o->'delRequests') = 'array' then o->'delRequests' else '[]'::jsonb end) r
               where lower(coalesce(r->>'email', '')) <> public.my_email()
                 and not coalesce(d->'delRequests', '[]'::jsonb) @> jsonb_build_array(r))
    or exists (select 1 from jsonb_array_elements(case when jsonb_typeof(d->'delRequests') = 'array' then d->'delRequests' else '[]'::jsonb end) r
               where lower(coalesce(r->>'email', '')) <> public.my_email()
                 and not coalesce(o->'delRequests', '[]'::jsonb) @> jsonb_build_array(r)) then
      raise exception 'You can only add or cancel your own delete requests';
    end if;
  end if;

  if (new.stage is distinct from old.stage or new.lost is distinct from old.lost or new.trade is distinct from old.trade
      or (d->'stage') is distinct from (o->'stage') or (d->'lost') is distinct from (o->'lost') or (d->'trade') is distinct from (o->'trade'))
     and not public.emp_can('edit') then
    raise exception 'You need Edit jobs access to change the stage, board or lost status';
  end if;
  if new.trade is distinct from old.trade and not public.emp_can('b_' || new.trade) then
    raise exception 'You don''t have access to that board';
  end if;

  if (d->'contract') is distinct from (o->'contract') and not public.emp_can('money') then
    raise exception 'You need See money access to change the contract price';
  end if;
  if (d->'payments') is distinct from (o->'payments') and not public.emp_can('payments') then
    raise exception 'You need Payments access to change payments';
  end if;
  if (d->'expenses') is distinct from (o->'expenses') and not public.emp_can('expenses') then
    raise exception 'You need Expenses access to change expenses';
  end if;
  if (d->'docs') is distinct from (o->'docs') and not (public.emp_can('files') or public.emp_can('payments') or public.emp_can('money')) then
    raise exception 'You need Documents access to change files';
  end if;
  -- notes: anyone may add one, signed as themselves; changing one takes being the one who wrote it
  -- (removing one takes "Delete anything", checked above)
  if exists (select 1
      from jsonb_array_elements(case when jsonb_typeof(o->'notes') = 'array' then o->'notes' else '[]'::jsonb end) a
      join jsonb_array_elements(case when jsonb_typeof(d->'notes') = 'array' then d->'notes' else '[]'::jsonb end) b on b->>'id' = a->>'id'
      where b is distinct from a
        and (lower(coalesce(a->>'byEmail', '')) <> public.my_email() or lower(coalesce(b->>'byEmail', '')) <> public.my_email())) then
    raise exception 'Only the person who wrote a note can edit it';
  end if;
  if exists (select 1
      from jsonb_array_elements(case when jsonb_typeof(d->'notes') = 'array' then d->'notes' else '[]'::jsonb end) b
      where coalesce(b->>'byEmail', '') <> '' and lower(b->>'byEmail') <> public.my_email()
        and not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(o->'notes') = 'array' then o->'notes' else '[]'::jsonb end) a
                        where a->>'id' = b->>'id')) then
    raise exception 'A new note is signed with your own name';
  end if;
  if (d->'workDesc') is distinct from (o->'workDesc') and not (public.emp_can('edit') or public.emp_can('payments')) then
    raise exception 'You need Edit jobs access to change the work description';
  end if;

  if (d - own_keys) is distinct from (o - own_keys) and not public.emp_can('edit') then
    raise exception 'You need Edit jobs access to change job details';
  end if;

  return new;
end;
$$;

drop trigger if exists guard_employee_job_update on public.jobs;
create trigger guard_employee_job_update
  before update on public.jobs
  for each row execute function public.guard_employee_job_update();

-- Estimates: employees keep reading, making and changing them; deleting needs "Delete anything".
drop policy if exists "employee estimates on their jobs" on public.estimates;
drop policy if exists "employee reads estimates" on public.estimates;
create policy "employee reads estimates" on public.estimates
  for select to authenticated using (job_id is not null and public.emp_estimates_job(job_id));
drop policy if exists "employee adds estimates" on public.estimates;
create policy "employee adds estimates" on public.estimates
  for insert to authenticated with check (job_id is not null and public.emp_estimates_job(job_id));
drop policy if exists "employee changes estimates" on public.estimates;
create policy "employee changes estimates" on public.estimates
  for update to authenticated
  using (job_id is not null and public.emp_estimates_job(job_id))
  with check (job_id is not null and public.emp_estimates_job(job_id));
drop policy if exists "employee deletes estimates" on public.estimates;
create policy "employee deletes estimates" on public.estimates
  for delete to authenticated using (job_id is not null and public.emp_estimates_job(job_id) and public.emp_can('delete'));

-- Customer links: same split (the apps only ever turn links off, but keep deletes behind the checkbox too).
drop policy if exists "employee links on their jobs" on public.estimate_links;
drop policy if exists "employee reads links" on public.estimate_links;
create policy "employee reads links" on public.estimate_links
  for select to authenticated using (public.emp_estimates_job(job_id));
drop policy if exists "employee adds links" on public.estimate_links;
create policy "employee adds links" on public.estimate_links
  for insert to authenticated with check (public.emp_estimates_job(job_id));
drop policy if exists "employee changes links" on public.estimate_links;
create policy "employee changes links" on public.estimate_links
  for update to authenticated using (public.emp_estimates_job(job_id)) with check (public.emp_estimates_job(job_id));
drop policy if exists "employee deletes links" on public.estimate_links;
create policy "employee deletes links" on public.estimate_links
  for delete to authenticated using (public.emp_estimates_job(job_id) and public.emp_can('delete'));

-- Estimate templates (the shared line-item library): same.
drop policy if exists "estimator access" on public.est_templates;
drop policy if exists "estimator reads templates" on public.est_templates;
create policy "estimator reads templates" on public.est_templates
  for select to authenticated using (public.emp_estimator());
drop policy if exists "estimator adds templates" on public.est_templates;
create policy "estimator adds templates" on public.est_templates
  for insert to authenticated with check (public.emp_estimator());
drop policy if exists "estimator changes templates" on public.est_templates;
create policy "estimator changes templates" on public.est_templates
  for update to authenticated using (public.emp_estimator()) with check (public.emp_estimator());
drop policy if exists "estimator deletes templates" on public.est_templates;
create policy "estimator deletes templates" on public.est_templates
  for delete to authenticated using (public.emp_estimator() and public.emp_can('delete'));

notify pgrst, 'reload schema';
