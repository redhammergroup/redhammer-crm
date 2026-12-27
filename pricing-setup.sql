-- Red Hammer CRM: the estimator's prices are Gabriel's to change, and everyone uses them.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
-- Replaces the est_settings rule in estimator-setup.sql.
--
-- est_settings holds the shared prices ('p:' keys from the estimator's Price List, Labor Rates,
-- Materials, supplier prices and countertop rates, plus xact_prices and option_library) and the
-- shared estimate number (est_counter). Everyone who makes estimates can read all of it; only
-- Gabriel can change prices; everyone can still move the estimate number on.

create or replace function public.is_price_key(k text)
returns boolean language sql immutable as $$
  select k in ('xact_prices', 'option_library') or k like 'p:%';
$$;
grant execute on function public.is_price_key(text) to authenticated;

drop policy if exists "estimator access" on public.est_settings;
drop policy if exists "estimator reads settings" on public.est_settings;
create policy "estimator reads settings" on public.est_settings
  for select to authenticated using (public.emp_estimator());
drop policy if exists "estimator writes settings" on public.est_settings;
create policy "estimator writes settings" on public.est_settings
  for insert to authenticated with check (public.emp_estimator() and not public.is_price_key(key));
drop policy if exists "estimator changes settings" on public.est_settings;
create policy "estimator changes settings" on public.est_settings
  for update to authenticated
  using (public.emp_estimator() and not public.is_price_key(key))
  with check (public.emp_estimator() and not public.is_price_key(key));
drop policy if exists "estimator removes settings" on public.est_settings;
create policy "estimator removes settings" on public.est_settings
  for delete to authenticated using (public.emp_estimator() and not public.is_price_key(key));
-- (Gabriel keeps "owner full access" from estimator-setup.sql)
