begin;

create table if not exists public.payment_events (
  id uuid primary key default gen_random_uuid(),
  transaction_key text,
  source_id text not null,
  package_name text not null,
  app_name text not null,
  amount numeric(12,2),
  received boolean not null default false,
  payee_name text,
  timestamp timestamptz not null,
  status text,
  transaction_id text,
  reference_id text,
  upi_id text,
  currency text,
  raw_title text,
  raw_body text,
  raw_text text,
  note text,
  masked_account text,
  created_at timestamptz not null default now()
);

-- Legacy rows intentionally remain unowned until an administrator assigns them.
-- Never let a newly registered account claim existing financial records.
alter table public.payment_events add column if not exists owner_id uuid references auth.users(id);
alter table public.payment_events add column if not exists transaction_key text;
alter table public.payment_events add column if not exists last_notification_at timestamptz;
alter table public.payment_events drop constraint if exists payment_events_source_id_key;
-- Hosted installations may have used a table constraint for this key.
alter table public.payment_events drop constraint if exists payment_events_transaction_key_key;
drop index if exists public.payment_events_transaction_key_uidx;
create unique index if not exists payment_events_owner_transaction_uidx
  on public.payment_events(owner_id, transaction_key);
create index if not exists payment_events_owner_timestamp_idx
  on public.payment_events(owner_id, timestamp desc);

alter table public.payment_events enable row level security;
-- Remove permissive policies, including policies from previous manual setups.
do $$ declare p record; begin
  for p in select policyname from pg_policies where schemaname = 'public' and tablename = 'payment_events' loop
    execute format('drop policy %I on public.payment_events', p.policyname);
  end loop;
end $$;
revoke all on public.payment_events from public, anon, authenticated;
grant select, insert, update on public.payment_events to authenticated;
create policy payment_owner_read on public.payment_events for select to authenticated
  using (owner_id = (select auth.uid()));
create policy payment_owner_insert on public.payment_events for insert to authenticated
  with check (owner_id = (select auth.uid()));
create policy payment_owner_update on public.payment_events for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));

-- Existing diagnostics may contain unrelated private notifications. Clients
-- no longer write them and have no access; administrative retention is separate.
do $$ begin
  if to_regclass('public.notification_diagnostics') is not null then
    alter table public.notification_diagnostics enable row level security;
    revoke all on public.notification_diagnostics from public, anon, authenticated;
  end if;
end $$;

-- SECURITY INVOKER keeps all reads/writes subject to the caller's owner policies.
create or replace function public.ingest_payment(p_payment jsonb)
returns uuid language plpgsql security invoker set search_path = '' as $$
declare
  caller uuid := auth.uid();
  result uuid;
  incoming_rank integer;
  payment_status text := p_payment->>'status';
  payment_amount numeric := (p_payment->>'amount')::numeric;
begin
  if caller is null then raise exception 'Authentication required' using errcode = '42501'; end if;
  if coalesce(p_payment->>'transaction_key', '') !~ '^v2:[0-9a-f]{64}$'
     or coalesce(p_payment->>'source_id', '') = ''
     or coalesce(p_payment->>'package_name', '') not in (
       'com.phonepe.app', 'com.google.android.apps.nbu.paisa.user',
       'com.google.android.apps.nbu.paisa.merchant', 'com.paytm.business', 'net.one97.paytm')
     or payment_amount is null or payment_amount <= 0 or payment_amount > 9999999999.99
     or payment_amount <> round(payment_amount, 2)
     or payment_status is null or payment_status not in ('success','pending','failed','reversed','unknown')
     or (p_payment->>'received')::boolean is distinct from true
     or p_payment->>'timestamp' is null
  then raise exception 'Invalid payment payload' using errcode = '22023'; end if;

  incoming_rank := case payment_status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end;

  insert into public.payment_events as existing (
    owner_id, transaction_key, source_id, package_name, app_name, amount, received,
    payee_name, timestamp, last_notification_at, status, transaction_id, reference_id,
    upi_id, currency, raw_title, raw_body, raw_text, note, masked_account
  ) values (
    caller, p_payment->>'transaction_key', p_payment->>'source_id', p_payment->>'package_name',
    p_payment->>'app_name', payment_amount, true, p_payment->>'payee_name',
    (p_payment->>'timestamp')::timestamptz, (p_payment->>'timestamp')::timestamptz,
    payment_status, p_payment->>'transaction_id', p_payment->>'reference_id',
    p_payment->>'upi_id', 'INR', p_payment->>'raw_title', p_payment->>'raw_body',
    p_payment->>'raw_text', p_payment->>'note', p_payment->>'masked_account'
  ) on conflict (owner_id, transaction_key) do update set
    -- Status advances monotonically, including out-of-order retries. A delayed
    -- pending/failed event cannot undo a success; a reversal remains final.
    status = case when
      (case excluded.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) >
      (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end)
      then excluded.status else existing.status end,
    raw_title = case when incoming_rank > (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) then excluded.raw_title else existing.raw_title end,
    raw_body = case when incoming_rank > (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) then excluded.raw_body else existing.raw_body end,
    raw_text = case when incoming_rank > (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) then excluded.raw_text else existing.raw_text end,
    timestamp = least(existing.timestamp, excluded.timestamp),
    last_notification_at = greatest(coalesce(existing.last_notification_at, existing.timestamp), excluded.last_notification_at),
    payee_name = coalesce(nullif(existing.payee_name, ''), excluded.payee_name),
    upi_id = coalesce(nullif(existing.upi_id, ''), excluded.upi_id),
    note = coalesce(nullif(existing.note, ''), excluded.note),
    masked_account = coalesce(nullif(existing.masked_account, ''), excluded.masked_account)
  returning id into result;
  return result;
end $$;
revoke all on function public.ingest_payment(jsonb) from public, anon;
grant execute on function public.ingest_payment(jsonb) to authenticated;

commit;

-- Capture reliability additions (also available as an upgrade migration).
-- Preserve duplicates for audit and resolve their old keys on ingestion.
begin;
alter table public.payment_events add column superseded_by uuid references public.payment_events(id);
alter table public.payment_events add constraint payment_not_self_superseded check (superseded_by is distinct from id);

-- Existing dashboards automatically stop counting superseded copies.
drop policy payment_owner_read on public.payment_events;
create policy payment_owner_read on public.payment_events for select to authenticated
  using (owner_id = (select auth.uid()) and superseded_by is null);

create table public.payment_key_aliases (
  owner_id uuid not null references auth.users(id),
  alias_key text not null check (alias_key ~ '^v2:[0-9a-f]{64}$'),
  canonical_key text not null check (canonical_key ~ '^v2:[0-9a-f]{64}$'),
  created_at timestamptz not null default now(),
  primary key(owner_id, alias_key),
  foreign key(owner_id, canonical_key) references public.payment_events(owner_id, transaction_key),
  check (alias_key <> canonical_key)
);
alter table public.payment_key_aliases enable row level security;
revoke all on public.payment_key_aliases from public, anon, authenticated;
grant select on public.payment_key_aliases to authenticated;
create policy payment_alias_owner_read on public.payment_key_aliases for select to authenticated
  using (owner_id = (select auth.uid()));

-- Reconciliation markers are administrator-owned. Normal ingestion may only
-- insert/update the original payment fields through its SECURITY INVOKER RPC.
revoke insert, update on public.payment_events from authenticated;
grant insert (id,owner_id,transaction_key,source_id,package_name,app_name,amount,received,
  payee_name,timestamp,last_notification_at,status,transaction_id,reference_id,upi_id,
  currency,raw_title,raw_body,raw_text,note,masked_account,created_at)
  on public.payment_events to authenticated;
grant update (owner_id,transaction_key,source_id,package_name,app_name,amount,received,
  payee_name,timestamp,last_notification_at,status,transaction_id,reference_id,upi_id,
  currency,raw_title,raw_body,raw_text,note,masked_account)
  on public.payment_events to authenticated;

create table public.payment_notification_diagnostics (
  owner_id uuid not null default auth.uid() references auth.users(id),
  id text not null check (length(id) between 1 and 128),
  captured_at timestamptz not null,
  created_at timestamptz not null default now(),
  package_name text not null check (package_name in ('com.phonepe.app',
    'com.google.android.apps.nbu.paisa.user','com.google.android.apps.nbu.paisa.merchant',
    'com.paytm.business','net.one97.paytm')),
  source_id text, notification_key text, post_time_ms bigint, event_time_ms bigint,
  transaction_key text,
  parse_outcome text not null check (parse_outcome in ('accepted','rejected','error')),
  metadata jsonb not null check (jsonb_typeof(metadata) = 'object'),
  primary key(owner_id,id)
);
create index payment_diagnostics_owner_time_idx on public.payment_notification_diagnostics(owner_id,captured_at desc);
alter table public.payment_notification_diagnostics enable row level security;
revoke all on public.payment_notification_diagnostics from public, anon, authenticated;
grant select, insert on public.payment_notification_diagnostics to authenticated;
create policy payment_diagnostics_owner_read on public.payment_notification_diagnostics for select to authenticated
  using (owner_id = (select auth.uid()));
create policy payment_diagnostics_owner_insert on public.payment_notification_diagnostics for insert to authenticated
  with check (owner_id = (select auth.uid()));
comment on table public.payment_notification_diagnostics is
  'Supported payment app callback evidence and parser reasons. Administrator retention: 30 days. No unrelated app content.';

create or replace function public.ingest_payment(p_payment jsonb)
returns uuid language plpgsql security invoker set search_path = '' as $$
declare
  caller uuid := auth.uid();
  result uuid;
  canonical_key text;
  incoming_rank integer;
  payment_status text := p_payment->>'status';
  payment_amount numeric := (p_payment->>'amount')::numeric;
begin
  if caller is null then raise exception 'Authentication required' using errcode = '42501'; end if;
  if coalesce(p_payment->>'transaction_key', '') !~ '^v2:[0-9a-f]{64}$'
     or coalesce(p_payment->>'source_id', '') = ''
     or coalesce(p_payment->>'package_name', '') not in (
       'com.phonepe.app', 'com.google.android.apps.nbu.paisa.user',
       'com.google.android.apps.nbu.paisa.merchant', 'com.paytm.business', 'net.one97.paytm')
     or payment_amount is null or payment_amount <= 0 or payment_amount > 9999999999.99
     or payment_amount <> round(payment_amount, 2)
     or payment_status is null or payment_status not in ('success','pending','failed','reversed','unknown')
     or (p_payment->>'received')::boolean is distinct from true
     or p_payment->>'timestamp' is null
  then raise exception 'Invalid payment payload' using errcode = '22023'; end if;

  select a.canonical_key into canonical_key from public.payment_key_aliases a
  where a.owner_id = caller and a.alias_key = p_payment->>'transaction_key';
  if canonical_key is not null then
    if not exists (select 1 from public.payment_events e where e.owner_id = caller
      and e.transaction_key = canonical_key and e.package_name = p_payment->>'package_name'
      and e.amount = payment_amount and e.superseded_by is null)
    then raise exception 'Alias payment mismatch' using errcode = '22023'; end if;
    p_payment := jsonb_set(p_payment, '{transaction_key}', to_jsonb(canonical_key));
  end if;

  incoming_rank := case payment_status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end;

  insert into public.payment_events as existing (
    owner_id, transaction_key, source_id, package_name, app_name, amount, received,
    payee_name, timestamp, last_notification_at, status, transaction_id, reference_id,
    upi_id, currency, raw_title, raw_body, raw_text, note, masked_account
  ) values (
    caller, p_payment->>'transaction_key', p_payment->>'source_id', p_payment->>'package_name',
    p_payment->>'app_name', payment_amount, true, p_payment->>'payee_name',
    (p_payment->>'timestamp')::timestamptz, (p_payment->>'timestamp')::timestamptz,
    payment_status, p_payment->>'transaction_id', p_payment->>'reference_id',
    p_payment->>'upi_id', 'INR', p_payment->>'raw_title', p_payment->>'raw_body',
    p_payment->>'raw_text', p_payment->>'note', p_payment->>'masked_account'
  ) on conflict (owner_id, transaction_key) do update set
    -- Status advances monotonically, including out-of-order retries. A delayed
    -- pending/failed event cannot undo a success; a reversal remains final.
    status = case when
      (case excluded.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) >
      (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end)
      then excluded.status else existing.status end,
    raw_title = case when incoming_rank > (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) then excluded.raw_title else existing.raw_title end,
    raw_body = case when incoming_rank > (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) then excluded.raw_body else existing.raw_body end,
    raw_text = case when incoming_rank > (case existing.status when 'reversed' then 4 when 'success' then 3 when 'failed' then 2 when 'pending' then 1 else 0 end) then excluded.raw_text else existing.raw_text end,
    timestamp = least(existing.timestamp, excluded.timestamp),
    last_notification_at = greatest(coalesce(existing.last_notification_at, existing.timestamp), excluded.last_notification_at),
    payee_name = coalesce(nullif(existing.payee_name, ''), excluded.payee_name),
    upi_id = coalesce(nullif(existing.upi_id, ''), excluded.upi_id),
    note = coalesce(nullif(existing.note, ''), excluded.note),
    masked_account = coalesce(nullif(existing.masked_account, ''), excluded.masked_account)
  returning id into result;
  return result;
end $$;
revoke all on function public.ingest_payment(jsonb) from public, anon;
grant execute on function public.ingest_payment(jsonb) to authenticated;

commit;
