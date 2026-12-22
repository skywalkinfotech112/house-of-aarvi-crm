-- House of Aarvi CRM: Expenses Module Migration (Production-Safe, Idempotent & Non-Destructive)
-- Target project: house-of-aarvi-crm (sincdpbfmckrbsenezmh)
-- Note: Non-destructive, transactional, and safe to rerun without replacing existing functions.

begin;

do $$
declare
  v_pin_fn_rettype text;
  v_pin_fn_kind text;
  v_pin_fn_retset boolean;
begin
  select
    pg_catalog.format_type(p.prorettype, null),
    p.prokind::text,
    p.proretset
  into
    v_pin_fn_rettype,
    v_pin_fn_kind,
    v_pin_fn_retset
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'private'
    and p.proname = 'has_valid_crm_pin'
    and p.pronargs = 0
    and pg_catalog.pg_get_function_identity_arguments(p.oid) = '';

  if not found then
    raise exception 'Required function private.has_valid_crm_pin() does not exist. Apply init_house_of_aarvi_crm first.';
  end if;

  if v_pin_fn_kind <> 'f' or v_pin_fn_retset or v_pin_fn_rettype <> 'boolean' then
    raise exception 'Existing private.has_valid_crm_pin() has incompatible signature (expected boolean function, found kind=%, return=%).', v_pin_fn_kind, v_pin_fn_rettype;
  end if;
end $$;

create table if not exists public.expenses (
  id text primary key,
  title text not null check (char_length(btrim(title)) > 0),
  category text not null check (char_length(btrim(category)) > 0),
  amount numeric(12,2) not null check (amount > 0),
  payment_method text not null default 'cash' check (payment_method in ('gpay', 'cash')),
  exp_date date not null,
  note text not null default '',
  created_by text not null default '',
  updated_by text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists expenses_exp_date_idx
  on public.expenses (exp_date desc, created_at desc);

create index if not exists expenses_category_idx
  on public.expenses (category);

do $$
declare
  v_rettype text;
  v_prokind text;
  v_proretset boolean;
  v_prosecdef boolean;
  v_prosrc text;
  v_proconfig text[];
begin
  select
    pg_catalog.format_type(p.prorettype, null),
    p.prokind::text,
    p.proretset,
    p.prosecdef,
    p.prosrc,
    p.proconfig
  into
    v_rettype,
    v_prokind,
    v_proretset,
    v_prosecdef,
    v_prosrc,
    v_proconfig
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.proname = 'touch_expense_updated_at'
    and p.pronargs = 0
    and pg_catalog.pg_get_function_identity_arguments(p.oid) = '';

  if found then
    if v_prokind <> 'f' or v_proretset or v_rettype <> 'trigger' then
      raise exception 'Existing public.touch_expense_updated_at() has incompatible signature (expected trigger-returning function, found kind=%, return=%).', v_prokind, v_rettype;
    end if;

    if coalesce(v_prosrc, '') !~* 'new\s*\.\s*updated_at\s*:=' then
      raise exception 'Existing public.touch_expense_updated_at() has incompatible body (expected assignment to NEW.updated_at).';
    end if;

    if v_prosecdef and not exists (
      select 1
      from pg_catalog.unnest(coalesce(v_proconfig, array[]::text[])) as u(cfg)
      where u.cfg like 'search_path=%'
    ) then
      raise exception 'Existing public.touch_expense_updated_at() is SECURITY DEFINER without an explicit search_path setting.';
    end if;
  else
    execute $fn$
      create function public.touch_expense_updated_at()
      returns trigger
      language plpgsql
      security invoker
      set search_path = ''
      as $body$
      begin
        new.updated_at := pg_catalog.now();
        return new;
      end;
      $body$;
    $fn$;
  end if;

  revoke all on function public.touch_expense_updated_at() from public, anon, authenticated;
end $$;

do $$
declare
  v_tgfoid oid;
  v_tgenabled text;
  v_tgdef text;
  v_expected_fn oid := pg_catalog.to_regprocedure('public.touch_expense_updated_at()')::oid;
begin
  select
    t.tgfoid,
    t.tgenabled::text,
    pg_catalog.pg_get_triggerdef(t.oid)
  into
    v_tgfoid,
    v_tgenabled,
    v_tgdef
  from pg_catalog.pg_trigger t
  where t.tgname = 'trg_expenses_updated_at'
    and t.tgrelid = 'public.expenses'::regclass
    and not t.tgisinternal;

  if found then
    if v_expected_fn is null or v_tgfoid <> v_expected_fn then
      raise exception 'Existing trigger trg_expenses_updated_at on public.expenses points to an unexpected function (oid=%).', v_tgfoid;
    end if;

    if v_tgenabled = 'D' then
      raise exception 'Existing trigger trg_expenses_updated_at on public.expenses is disabled.';
    end if;

    if coalesce(v_tgdef, '') !~* '\yBEFORE\s+UPDATE\s+ON\s+(?:"?public"?\.)?"?expenses"?\s+FOR\s+EACH\s+ROW\y' then
      raise exception 'Existing trigger trg_expenses_updated_at has incompatible definition: %', v_tgdef;
    end if;
  else
    create trigger trg_expenses_updated_at
      before update on public.expenses
      for each row
      execute function public.touch_expense_updated_at();
  end if;
end $$;

alter table public.expenses enable row level security;

revoke all on table public.expenses from public, anon, authenticated;
grant select, insert, update, delete on table public.expenses to anon, authenticated;

do $$
declare
  v_spec record;
  v_permissive text;
  v_cmd text;
  v_roles name[];
  v_qual text;
  v_with_check text;
begin
  for v_spec in
    select *
    from (values
      ('expenses_select_with_pin', 'SELECT', true,  false),
      ('expenses_insert_with_pin', 'INSERT', false, true),
      ('expenses_update_with_pin', 'UPDATE', true,  true),
      ('expenses_delete_with_pin', 'DELETE', true,  false)
    ) as s(policy_name, expected_cmd, need_qual, need_check)
  loop
    select
      p.permissive,
      p.cmd,
      p.roles,
      p.qual,
      p.with_check
    into
      v_permissive,
      v_cmd,
      v_roles,
      v_qual,
      v_with_check
    from pg_catalog.pg_policies p
    where p.schemaname = 'public'
      and p.tablename = 'expenses'
      and p.policyname = v_spec.policy_name;

    if found then
      if v_permissive <> 'PERMISSIVE' or v_cmd <> v_spec.expected_cmd then
        raise exception 'Existing RLS policy % on public.expenses has incompatible type/command (permissive=%, cmd=%).', v_spec.policy_name, v_permissive, v_cmd;
      end if;

      if not (
        v_roles @> array['anon', 'authenticated']::name[]
        and v_roles <@ array['anon', 'authenticated']::name[]
      ) then
        raise exception 'Existing RLS policy % on public.expenses has unexpected roles: %', v_spec.policy_name, v_roles;
      end if;

      if v_spec.need_qual and coalesce(v_qual, '') !~* 'private\.has_valid_crm_pin\s*\(\s*\)' then
        raise exception 'Existing RLS policy % on public.expenses has incompatible USING expression: %', v_spec.policy_name, v_qual;
      end if;

      if v_spec.need_check and coalesce(v_with_check, '') !~* 'private\.has_valid_crm_pin\s*\(\s*\)' then
        raise exception 'Existing RLS policy % on public.expenses has incompatible WITH CHECK expression: %', v_spec.policy_name, v_with_check;
      end if;
    else
      if v_spec.expected_cmd = 'SELECT' then
        execute pg_catalog.format(
          'create policy %I on public.expenses for select to anon, authenticated using ((select private.has_valid_crm_pin()))',
          v_spec.policy_name
        );
      elsif v_spec.expected_cmd = 'INSERT' then
        execute pg_catalog.format(
          'create policy %I on public.expenses for insert to anon, authenticated with check ((select private.has_valid_crm_pin()))',
          v_spec.policy_name
        );
      elsif v_spec.expected_cmd = 'UPDATE' then
        execute pg_catalog.format(
          'create policy %I on public.expenses for update to anon, authenticated using ((select private.has_valid_crm_pin())) with check ((select private.has_valid_crm_pin()))',
          v_spec.policy_name
        );
      elsif v_spec.expected_cmd = 'DELETE' then
        execute pg_catalog.format(
          'create policy %I on public.expenses for delete to anon, authenticated using ((select private.has_valid_crm_pin()))',
          v_spec.policy_name
        );
      end if;
    end if;
  end loop;
end $$;

commit;
