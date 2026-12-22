create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.app_config (
  key text primary key,
  value_hash text not null,
  updated_at timestamptz not null default now()
);
revoke all on table private.app_config from public, anon, authenticated;

-- REDACTED: The initial `private.app_config` seed containing the live CRM PIN
-- and salt has been removed from version control. Configure it out-of-band on
-- any fresh database by following supabase/BOOTSTRAP_CRM_PIN.md.

create or replace function private.has_valid_crm_pin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from private.app_config c
    where c.key = 'crm_pin_hash'
      and c.value_hash = pg_catalog.encode(
        pg_catalog.sha256(
          -- REDACTED: Replace <CRM_PIN_SALT> out-of-band with your configured salt
          -- matching private.app_config (see supabase/BOOTSTRAP_CRM_PIN.md).
          ('<CRM_PIN_SALT>:' || pg_catalog.btrim(coalesce(
            (nullif(pg_catalog.current_setting('request.headers', true), '')::jsonb ->> 'x-crm-pin'),
            ''
          )))::bytea
        ),
        'hex'
      )
  );
$$;

create or replace function public.verify_crm_pin()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$
  select private.has_valid_crm_pin();
$$;

create table if not exists public.bookings (
  id text primary key,
  customer text not null,
  mobile text not null default '',
  design text not null,
  book_date date not null,
  return_date date not null,
  price numeric(12,2) not null check (price >= 0),
  advance numeric(12,2) not null default 0 check (advance >= 0 and advance <= price),
  payment_method text not null default 'gpay' check (payment_method in ('gpay', 'cash')),
  note text not null default '',
  returned boolean not null default false,
  returned_at timestamptz,
  deleted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint bookings_return_after_book check (return_date >= book_date)
);

create index if not exists bookings_active_book_date_idx
  on public.bookings (book_date, customer)
  where deleted_at is null;

create index if not exists bookings_active_design_dates_idx
  on public.bookings (lower(design), book_date, return_date)
  where deleted_at is null;

create index if not exists bookings_trash_deleted_at_idx
  on public.bookings (deleted_at desc)
  where deleted_at is not null;

create or replace function private.guard_booking_writes()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  NEW.updated_at := now();
  if NEW.deleted_at is null then
    if exists (
      select 1
      from public.bookings b
      where b.id <> NEW.id
        and b.deleted_at is null
        and lower(b.design) = lower(NEW.design)
        and b.book_date <= NEW.return_date
        and b.return_date >= NEW.book_date
    ) then
      raise exception 'This design is already booked for the selected date range.'
        using errcode = '23P01';
    end if;
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_guard_booking_writes on public.bookings;
create trigger trg_guard_booking_writes
  before insert or update on public.bookings
  for each row
  execute function private.guard_booking_writes();

alter table public.bookings enable row level security;

grant usage on schema private to anon, authenticated;
revoke all on all tables in schema private from public, anon, authenticated;
grant execute on function private.has_valid_crm_pin() to anon, authenticated;
grant execute on function private.guard_booking_writes() to anon, authenticated;

grant select, insert, update, delete on table public.bookings to anon, authenticated;
grant execute on function public.verify_crm_pin() to anon, authenticated;

drop policy if exists bookings_select_with_pin on public.bookings;
create policy bookings_select_with_pin on public.bookings
  for select to anon, authenticated
  using ((select private.has_valid_crm_pin()));

drop policy if exists bookings_insert_with_pin on public.bookings;
create policy bookings_insert_with_pin on public.bookings
  for insert to anon, authenticated
  with check ((select private.has_valid_crm_pin()));

drop policy if exists bookings_update_with_pin on public.bookings;
create policy bookings_update_with_pin on public.bookings
  for update to anon, authenticated
  using ((select private.has_valid_crm_pin()))
  with check ((select private.has_valid_crm_pin()));

drop policy if exists bookings_delete_with_pin on public.bookings;
create policy bookings_delete_with_pin on public.bookings
  for delete to anon, authenticated
  using ((select private.has_valid_crm_pin()));
