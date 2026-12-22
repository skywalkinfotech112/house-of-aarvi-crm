alter table public.bookings
  add column if not exists gpay_paid numeric(12,2) not null default 0,
  add column if not exists cash_paid numeric(12,2) not null default 0,
  add column if not exists payment_log jsonb not null default '[]'::jsonb,
  add column if not exists deposit numeric(12,2) not null default 0,
  add column if not exists deposit_method text not null default 'cash',
  add column if not exists deposit_returned boolean not null default false,
  add column if not exists deposit_returned_at timestamptz,
  add column if not exists created_by text not null default '',
  add column if not exists updated_by text not null default '';

alter table public.bookings drop constraint if exists bookings_payment_method_check;
alter table public.bookings add constraint bookings_payment_method_check
  check (payment_method in ('gpay', 'cash', 'split'));

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'bookings_gpay_paid_check' and conrelid = 'public.bookings'::regclass) then
    alter table public.bookings add constraint bookings_gpay_paid_check check (gpay_paid >= 0);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'bookings_cash_paid_check' and conrelid = 'public.bookings'::regclass) then
    alter table public.bookings add constraint bookings_cash_paid_check check (cash_paid >= 0);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'bookings_deposit_check' and conrelid = 'public.bookings'::regclass) then
    alter table public.bookings add constraint bookings_deposit_check check (deposit >= 0);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'bookings_deposit_method_check' and conrelid = 'public.bookings'::regclass) then
    alter table public.bookings add constraint bookings_deposit_method_check check (deposit_method in ('gpay', 'cash'));
  end if;
end $$;

update public.bookings
set
  gpay_paid = case when payment_method = 'gpay' then advance else 0 end,
  cash_paid = case when payment_method = 'cash' then advance else 0 end
where gpay_paid = 0 and cash_paid = 0 and advance > 0;
