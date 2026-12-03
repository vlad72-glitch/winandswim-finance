-- ============================================================
-- Win and Swim Finance — Supabase schema
-- Paste this whole file into the Supabase SQL Editor and Run.
-- Safe to re-run: everything is idempotent.
-- ============================================================

-- ---------- tables ----------

create table if not exists public.categories (
  id             bigint generated always as identity primary key,
  name           text not null unique,
  kind           text not null check (kind in ('income','expense')),
  exclude_from_pl boolean not null default false,  -- transfers/loans/card-processor payouts: shown but not in profit
  sort_order     int  not null default 0,
  created_at     timestamptz not null default now()
);

create table if not exists public.transactions (
  id                  bigint generated always as identity primary key,
  account_iban        text not null default 'MANUAL',   -- Rabobank "IBAN/BBAN"; 'MANUAL' for hand-entered rows
  sequence_no         bigint,                            -- Rabobank "Volgnr"; null for manual rows
  booking_date        date not null,                     -- "Datum"
  amount_cents        bigint not null,                   -- signed cents; negative = money out
  currency            text not null default 'EUR',       -- "Munt"
  counterparty_iban   text not null default '',          -- "Tegenrekening IBAN/BBAN"
  counterparty_name   text not null default '',          -- "Naam tegenpartij"
  description         text not null default '',          -- Omschrijving-1..3 joined
  code                text not null default '',          -- Rabobank "Code"
  transaction_ref     text not null default '',          -- "Transactiereferentie"
  balance_after_cents bigint,                            -- "Saldo na trn"
  category_id         bigint references public.categories(id) on delete set null,
  report_date         date,                               -- month the cost/income belongs to, when it differs from booking_date (e.g. invoices paid a month later)
  source              text not null default 'import' check (source in ('import','manual')),
  created_at          timestamptz not null default now(),
  -- (IBAN, Volgnr) uniquely identifies a booked Rabobank transaction, so
  -- re-uploading overlapping CSV exports can never create duplicates.
  -- Manual rows have sequence_no = null and never collide (NULLS DISTINCT).
  constraint transactions_dedupe unique (account_iban, sequence_no)
);

create index if not exists transactions_date_idx     on public.transactions (booking_date desc);
create index if not exists transactions_category_idx on public.transactions (category_id);

create table if not exists public.rules (
  id          bigint generated always as identity primary key,
  keyword     text not null,
  match_field text not null default 'any' check (match_field in ('counterparty','description','any')),
  category_id bigint not null references public.categories(id) on delete cascade,
  priority    int not null default 100,   -- lower = checked first
  shift_months int not null default 0,    -- -1 = invoice covers the previous month (report_date shifts back)
  created_at  timestamptz not null default now()
);

-- columns added after the first release (no-ops on fresh installs)
alter table public.transactions add column if not exists report_date date;
alter table public.rules add column if not exists shift_months int not null default 0;
alter table public.categories add column if not exists exclude_from_pl boolean not null default false;
-- investments (Nov 2026): cost categories Vlad chose to spend on (equipment, a campaign, a
-- course), not running costs. They still count in profit; the Dashboard and monthly_summary()
-- also give the profit before them.
alter table public.categories add column if not exists is_investment boolean not null default false;
-- The app's three views (Dec 2026): is_core marks the mandatory running costs (pool, salaries,
-- Eversports fees, insurance, bank fees); every other cost category counts as an extra.
-- is_personal marks income outside the business (a salary). Keep such a category
-- exclude_from_pl = true so it never touches profit, btw or monthly_summary.
alter table public.categories add column if not exists is_core boolean not null default false;
alter table public.categories add column if not exists is_personal boolean not null default false;

-- btw (Oct 2026, when Win and Swim left the KOR). A category's vat_code is the default for
-- its rows; a transaction's vat_code overrides it; vat_cents pins the exact btw on one row
-- (e.g. the month the KOR ended, when only part of the month carries btw).
-- Codes: none, nl9 / nl21 (btw included in the amount), rc_eu / rc_world (btw shifted to us).
alter table public.categories   add column if not exists vat_code text not null default 'none';
alter table public.transactions add column if not exists vat_code text;
alter table public.transactions add column if not exists vat_cents bigint;
do $$ begin
  alter table public.categories add constraint categories_vat_code_check
    check (vat_code in ('none','nl9','nl21','rc_eu','rc_world'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.transactions add constraint transactions_vat_code_check
    check (vat_code is null or vat_code in ('none','nl9','nl21','rc_eu','rc_world'));
exception when duplicate_object then null; end $$;

create table if not exists public.imports (
  id            bigint generated always as identity primary key,
  filename      text not null,
  added_count   int not null,
  skipped_count int not null,
  imported_at   timestamptz not null default now()
);

-- ---------- row level security ----------
-- Financial data: NOTHING is readable or writable without being logged in.
-- There is deliberately no policy for the anon role.

alter table public.categories   enable row level security;
alter table public.transactions enable row level security;
alter table public.rules        enable row level security;
alter table public.imports      enable row level security;

drop policy if exists "authenticated full access" on public.categories;
create policy "authenticated full access" on public.categories
  for all to authenticated using (true) with check (true);

drop policy if exists "authenticated full access" on public.transactions;
create policy "authenticated full access" on public.transactions
  for all to authenticated using (true) with check (true);

drop policy if exists "authenticated full access" on public.rules;
create policy "authenticated full access" on public.rules
  for all to authenticated using (true) with check (true);

drop policy if exists "authenticated full access" on public.imports;
create policy "authenticated full access" on public.imports
  for all to authenticated using (true) with check (true);

-- ---------- seed data (only when categories is empty) ----------

do $$
declare
  pool_rental_id bigint;
begin
  if not exists (select 1 from public.categories) then
    insert into public.categories (name, kind, sort_order) values
      ('Lesson fees',   'income',  1),
      ('Other income',  'income',  2),
      ('Pool rental',   'expense', 10),
      ('Salaries',      'expense', 11),
      ('Insurance',     'expense', 12),
      ('Marketing',     'expense', 13),
      ('Materials',     'expense', 14),
      ('Software',      'expense', 15),
      ('Bank fees',     'expense', 16),
      ('Other expense', 'expense', 17);

    select id into pool_rental_id from public.categories where name = 'Pool rental';

    -- Example auto-categorization rule; manage rules in the app's Settings.
    insert into public.rules (keyword, match_field, category_id, priority)
    values ('optisport', 'any', pool_rental_id, 10);
  end if;
end $$;

-- one "Investment" category to move chosen costs into, unless an investment category exists
-- already (so a renamed or replaced one isn't brought back)
insert into public.categories (name, kind, sort_order, is_investment)
select 'Investment', 'expense', (select coalesce(max(sort_order), 0) + 1 from public.categories), true
where not exists (select 1 from public.categories where is_investment)
on conflict (name) do nothing;
