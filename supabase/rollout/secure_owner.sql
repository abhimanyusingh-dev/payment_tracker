-- Reviewed production cutover. Replace the owner email before execution.
-- The verified Auth user must already exist with a confirmed email address.
begin;
set local lock_timeout = '10s';
set local statement_timeout = '60s';
select set_config('payment_tracker.rollout_owner_email', 'REPLACE_WITH_OWNER_EMAIL', true);

do $$ begin
  if (select count(*) from auth.users where lower(email) = lower(current_setting('payment_tracker.rollout_owner_email')) and email_confirmed_at is not null) <> 1 then
    raise exception 'Exactly one confirmed owner account must exist before rollout';
  end if;
end $$;

-- Block concurrent legacy inserts only for this short atomic cutover.
lock table public.payment_events in access exclusive mode;
create schema if not exists payment_rollout_backups;
revoke all on schema payment_rollout_backups from public, anon, authenticated;
create table payment_rollout_backups.payment_events_before_security_20261210 as
  select * from public.payment_events;
alter table payment_rollout_backups.payment_events_before_security_20261210 enable row level security;
revoke all on payment_rollout_backups.payment_events_before_security_20261210 from public, anon, authenticated;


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


-- Only the new ownership column is changed on existing records.
update public.payment_events
set owner_id = (select id from auth.users where lower(email) = lower(current_setting('payment_tracker.rollout_owner_email')) and email_confirmed_at is not null)
where owner_id is null;

do $$ begin
  if (select count(*) from public.payment_events) <> (select count(*) from payment_rollout_backups.payment_events_before_security_20261210) then
    raise exception 'Payment row count changed; rolling back';
  end if;
  if exists (
    select 1 from payment_rollout_backups.payment_events_before_security_20261210 b
    left join public.payment_events p using(id)
    where p.id is null or (to_jsonb(p) - 'owner_id' - 'last_notification_at') is distinct from to_jsonb(b)
  ) then
    raise exception 'Original payment data changed; rolling back';
  end if;
  if exists (select 1 from public.payment_events where owner_id is null) then
    raise exception 'Unassigned payments remain; rolling back';
  end if;
end $$;
commit;
