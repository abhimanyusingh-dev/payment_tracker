-- Additive diagnostics only. Payment ingestion and payment identity are untouched.
begin;
create table public.phonepe_notification_diagnostics (
  owner_id uuid not null default auth.uid() references auth.users(id),
  id text not null check (length(id) between 1 and 128),
  captured_at timestamptz not null,
  created_at timestamptz not null default now(),
  package_name text not null check (package_name = 'com.phonepe.app'),
  source_id text,
  notification_key text,
  post_time_ms bigint,
  event_time_ms bigint,
  transaction_key text,
  parse_outcome text not null check (parse_outcome in ('accepted', 'rejected', 'error')),
  metadata jsonb not null check (jsonb_typeof(metadata) = 'object'),
  primary key (owner_id, id)
);
create index phonepe_diagnostics_owner_time_idx
  on public.phonepe_notification_diagnostics(owner_id, captured_at desc);
alter table public.phonepe_notification_diagnostics enable row level security;
revoke all on public.phonepe_notification_diagnostics from public, anon, authenticated;
grant select, insert on public.phonepe_notification_diagnostics to authenticated;
create policy phonepe_diagnostics_owner_read
  on public.phonepe_notification_diagnostics for select to authenticated
  using (owner_id = (select auth.uid()));
create policy phonepe_diagnostics_owner_insert
  on public.phonepe_notification_diagnostics for insert to authenticated
  with check (owner_id = (select auth.uid()));
comment on table public.phonepe_notification_diagnostics is
  'PhonePe callback snapshots for duplicate investigation. Contains private payment metadata. Each callback is independent of payment deduplication; binary images are omitted.';
commit;
