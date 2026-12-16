# Payment ingestion contract

Both clients authenticate using a provisioned Supabase email/password owner account. Publishable/anon keys identify the project; the signed-in user's JWT supplies authorization. The Android collector restores its session from local storage in the UI and headless engines. Passwords are not persisted by the app.

## Write path

Use the authenticated Supabase RPC `ingest_payment` with a `p_payment` JSON object. There is no separate `/payments` HTTP server in this repository.

```json
{
  "p_payment": {
    "transaction_key": "v2:<64 lowercase SHA-256 hex characters>",
    "source_id": "android-notification-id",
    "package_name": "com.phonepe.app",
    "app_name": "PhonePe",
    "amount": 250,
    "received": true,
    "payee_name": "Sender name",
    "timestamp": "2026-12-10T10:00:00Z",
    "status": "success",
    "transaction_id": "123456789012",
    "reference_id": "123456789012",
    "currency": "INR"
  }
}
```

Optional fields: `upi_id`, `raw_title`, `raw_body`, `raw_text`, `note`, `masked_account`.

The server derives `owner_id` from `auth.uid()`, ignoring any owner value in the payload. The RPC returns the canonical payment UUID. The client removes an immutable outbox job only after receiving this acknowledgement. Failed requests remain queued for retry.

`transaction_key` is unique within an owner account. Reference identity excludes status and mutable content. PhonePe chat identity uses the notification source ID, validated message timestamp, sender and message text. Other fallback identity includes the notification occurrence time to preserve independent receipts. Administrator-verified aliases redirect older keys before ingestion and require matching package/amount. `source_id` is metadata and may be reused. Status precedence is unknown < pending < failed < success < reversed. The first notification time is preserved; `last_notification_at` tracks the most recent observed post time. Duplicate delivery does not create a new row or downgrade a settled payment.

## Read path

Authenticated Supabase reads of `public.payment_events` return only rows where `owner_id = auth.uid()` and `superseded_by IS NULL`. Original superseded rows remain for administrator audit. `payment_key_aliases` is owner-readable and administrator-writable; the Android cache applies its mappings before downloading history, without rewriting leased upload jobs. The dashboard additionally filters `received = true` and `status = success`. Legacy rows with no owner are hidden until explicitly assigned by an administrator.

No anonymous read/write policies are provided. Supported payment-app callbacks
upload to the separate owner-protected `payment_notification_diagnostics` table,
including parser reasons, parsed keys and locally committed keys. Callback IDs are
independent of payment identity. The local diagnostic queue holds at most 5,000
entries per owner; administrators should delete cloud diagnostics older than 30
days. The original PhonePe-only and legacy diagnostic tables remain unchanged.
No unrelated application notifications are persisted by this capture path.

## Client configuration

Flutter accepts `SUPABASE_URL` and `SUPABASE_ANON_KEY` through `--dart-define` or `--dart-define-from-file=config/flutter.local.json`. The dashboard uses `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY`. Service-role keys and account passwords must not be embedded in either client.
