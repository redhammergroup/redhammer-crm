-- Red Hammer CRM: each salesman's own board columns (rename, add, delete, move).
-- They start as Gabriel's columns; once a salesman changes a board, that board is his.
-- Paste into Supabase > SQL Editor > New snippet, then Run. Safe to run again.
--
-- data has the same shape as the owner's settings: {stageLabels, customStages, removedStages, colOrder},
-- each keyed by board ("roofing", "other"). A board missing here uses Gabriel's.

create table if not exists public.boards (
  email text primary key,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.boards enable row level security;

drop policy if exists "owner full access" on public.boards;
create policy "owner full access" on public.boards
  for all to authenticated using (public.is_owner()) with check (public.is_owner());

-- a salesman (an active employee with "Only sees their own leads") keeps his own row
drop policy if exists "salesman own board" on public.boards;
create policy "salesman own board" on public.boards
  for all to authenticated
  using (lower(email) = public.my_email())
  with check (lower(email) = public.my_email() and public.emp_can('own'));

grant select, insert, update, delete on public.boards to authenticated;
