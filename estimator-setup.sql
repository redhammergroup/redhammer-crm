-- Red Hammer CRM: estimator tables and customer estimate links.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Needs setup.sql, employees-setup.sql and salesman-setup.sql to have been run first (they have).
--
-- The estimator app (redhammer-estimator) signs in with the same login as the CRM and keeps its
-- estimates here, tied to a CRM job. Photos and sent PDFs go in the "files" bucket under the job's
-- folder ({jobId}/est/... and {jobId}/docs/...), so the existing file rules already cover them.
-- Estimates with no job keep photos under est-<id>/, which only the owner can reach.

-- Estimates: one row per estimate. "data" holds the full estimate as the estimator saves it.
create table if not exists public.estimates (
  id uuid primary key default gen_random_uuid(),
  job_id text references public.jobs(id) on delete set null,
  name text,
  est_num text,
  status text not null default 'draft',
  customer_name text,
  customer_phone text,
  customer_email text,
  customer_address text,
  customer_city text,
  customer_zip text,
  estimate_date date,
  claim_number text,
  adjuster text,
  trade text,
  subtotal numeric(12,2),
  overhead_profit numeric(12,2),
  tax numeric(12,2),
  total numeric(12,2),
  markup_pct numeric(6,2),
  tax_pct numeric(6,2),
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists estimates_job_id on public.estimates (job_id);
create index if not exists estimates_est_num on public.estimates (est_num);

-- Estimator line-item templates and settings (estimate counter, option library, Xactimate prices).
create table if not exists public.est_templates (
  id uuid primary key default gen_random_uuid(),
  name text,
  trade text,
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.est_settings (
  key text primary key,
  value text
);

-- Customer links: a long random token that opens one sent PDF on estimate.html.
-- Nobody signed out can read this table; the estimate-view edge function looks tokens up.
create table if not exists public.estimate_links (
  token text primary key default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  job_id text not null references public.jobs(id) on delete cascade,
  estimate_id uuid references public.estimates(id) on delete set null,
  kind text,
  title text,
  customer_name text,
  file_path text not null,
  disabled boolean not null default false,
  views int not null default 0,
  last_viewed_at timestamptz,
  last_alert_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists estimate_links_job_id on public.estimate_links (job_id);

alter table public.estimates enable row level security;
alter table public.est_templates enable row level security;
alter table public.est_settings enable row level security;
alter table public.estimate_links enable row level security;

-- Who may work on estimates for a job: the owner, or an employee who can see the job
-- (board + salesman rules from salesman-setup.sql) and has Edit jobs or See money access.
-- Partners are never employees, so they get nothing here.
create or replace function public.emp_estimates_job(jid text)
returns boolean language sql stable security definer set search_path = public as $$
  select (public.emp_can('edit') or public.emp_can('money'))
     and exists (select 1 from public.jobs j where j.id = jid and public.emp_sees_job(j.trade, j.data));
$$;
create or replace function public.emp_estimator()
returns boolean language sql stable security definer set search_path = public as $$
  select public.emp_can('edit') or public.emp_can('money');
$$;
-- Whether the signed-in login may use the estimator at all (the polish edge function checks this).
create or replace function public.can_estimate()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_owner() or public.emp_estimator();
$$;
grant execute on function public.emp_estimates_job(text) to authenticated;
grant execute on function public.emp_estimator() to authenticated;
grant execute on function public.can_estimate() to authenticated;

-- Estimates
drop policy if exists "owner full access" on public.estimates;
create policy "owner full access" on public.estimates
  for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "employee estimates on their jobs" on public.estimates;
create policy "employee estimates on their jobs" on public.estimates
  for all to authenticated
  using (job_id is not null and public.emp_estimates_job(job_id))
  with check (job_id is not null and public.emp_estimates_job(job_id));

-- Links
drop policy if exists "owner full access" on public.estimate_links;
create policy "owner full access" on public.estimate_links
  for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "employee links on their jobs" on public.estimate_links;
create policy "employee links on their jobs" on public.estimate_links
  for all to authenticated
  using (public.emp_estimates_job(job_id))
  with check (public.emp_estimates_job(job_id));

-- Templates and settings: shared by everyone who can make estimates.
drop policy if exists "owner full access" on public.est_templates;
create policy "owner full access" on public.est_templates
  for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "estimator access" on public.est_templates;
create policy "estimator access" on public.est_templates
  for all to authenticated using (public.emp_estimator()) with check (public.emp_estimator());

drop policy if exists "owner full access" on public.est_settings;
create policy "owner full access" on public.est_settings
  for all to authenticated using (public.is_owner()) with check (public.is_owner());
drop policy if exists "estimator access" on public.est_settings;
create policy "estimator access" on public.est_settings
  for all to authenticated using (public.emp_estimator()) with check (public.emp_estimator());

revoke all on public.estimates, public.est_templates, public.est_settings, public.estimate_links from anon;
grant select, insert, update, delete on public.estimates, public.est_templates, public.est_settings, public.estimate_links to authenticated;

-- Live sync so the CRM card updates while an estimate is being drafted.
do $$
begin
  begin alter publication supabase_realtime add table public.estimates; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.estimate_links; exception when duplicate_object then null; end;
end $$;

notify pgrst, 'reload schema';
