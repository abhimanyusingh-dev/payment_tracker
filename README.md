# Payment Tracker

An Android notification collector and React dashboard for incoming PhonePe, Google Pay, and Paytm payments. Both clients sign in to the same private Supabase owner account.

Production database rollout completed on 10 December 2026: all 973 existing payments were assigned to the confirmed owner, with zero changes to their original fields. A private database snapshot and local backup were retained. Anonymous payment access and public sign-ups are disabled. Detailed verification and the applied SQL are stored locally in the Git-ignored `.rollout-backups/` directory. Updated clients must sign in with the owner account.

## Setup and rollout

The secure clients require the new database migration. Coordinate the Android and dashboard rollout: old anonymous clients will stop working after the migration.

1. In Supabase Auth, create one confirmed email/password user for the owner. Disable public sign-ups for this private installation. Use this account on Android and in the dashboard. Never put its password or a service-role key in build configuration.
2. Back up the existing database. Review and apply `supabase/migrations/20261210153541_secure_payment_ingestion.sql` through the Supabase SQL editor or your migration workflow. `supabase/payment_events.sql` contains the equivalent setup for a new database; use one path, not both.
3. Existing payment records are preserved with `owner_id = NULL`, which makes them inaccessible to clients. As a database administrator, verify the intended owner's UUID in Auth and explicitly assign only the relevant legacy rows:

   ```sql
   update public.payment_events
   set owner_id = 'REPLACE_WITH_VERIFIED_OWNER_UUID'::uuid
   where owner_id is null;
   ```

   Run the statement only when all unowned records belong to that owner; otherwise narrow its predicate. No client can claim legacy records. Old transaction keys remain unchanged; review overlapping legacy records if notifications are replayed across the rollout boundary.
4. Build and deploy both clients, then sign in. Check a test receipt with the device offline, restart the app, reconnect, and verify one successful payment appears on the dashboard.

The migration replaces existing policies on `payment_events`, removes anonymous access, scopes records to their authenticated owner, removes the uniqueness constraint on reusable Android notification IDs, and adds the `ingest_payment` RPC. Existing diagnostics are inaccessible to clients. Review/delete old diagnostics using an administrator account according to your retention needs.

## Android collector

Use Flutter with Dart 3.9.2 or newer and an Android SDK. The notification collector is Android-only.

```sh
flutter pub get
cp config/flutter.example.json config/flutter.local.json
# Fill in the Supabase URL and publishable/anon key in the local JSON file.
flutter run --dart-define-from-file=config/flutter.local.json
```

The previous untracked `lib/supabase_config.dart` is no longer used. Configuration now comes from Dart defines, so a clean checkout does not depend on that file.

After signing in, grant notification access. Valid payments are committed to an app-private SQLite outbox before any network call. Queued jobs survive application restarts and retry with exponential backoff (up to 15 minutes) while the collector engine runs. A terminated engine resumes recovery when the app or headless notification engine starts again; Android force-stop still requires reopening the app. The UI displays the pending count.

The Android feed reads a separate persistent SQLite payment history, including after a restart with no internet. Capture writes the history and upload job in the same transaction; successful uploads remove only the job. Existing installations upgrade the database in place and copy pending jobs into history without changing their retry state or login.

On opening/resuming the feed, pressing **Sync payments**, and every five minutes while the app is in the foreground, the app uploads due jobs and downloads the owner's incoming payments in pages of 250 immutable database IDs. It scans the complete history so older status changes are also reconciled. Downloaded records never create upload jobs. Each committed page survives an interrupted download; the last-sync time advances only after all pages finish. Legacy records without transaction keys use their database UUIDs and remain separate payments.

The feed loads the latest 50 saved payments, with **Load older payments** to browse the rest locally. Cards distinguish **Waiting to upload** from **Synced**. Saved records remain on the phone after upload and are available offline once captured or downloaded; the first download requires internet. History and pending jobs are isolated by owner, hidden after sign-out, and available again when that owner signs back in. Clearing app data or uninstalling removes the local cache; synchronized records can be downloaded again.

Sign-out disables capture locally before attempting token sign-out. Pending jobs remain associated with their original account and resume when that same account signs in again. Uninstalling the app or clearing its data removes unsynchronized jobs. Android app backups are disabled for the session/outbox database. Raw notifications from unrelated apps are neither logged nor uploaded.

## Capture reliability update (1.0.5+6)

Apply `supabase/migrations/20261215143949_payment_capture_reliability.sql` before
installing this build. This migration was applied to production on 15 December
2026. Fresh databases can use the complete `supabase/payment_events.sql` instead.

- Google Pay Business receipt titles remain incoming when their body explains
  that the amount will be sent to the bank account. Outgoing payments, requests,
  summaries and standalone bank-settlement totals remain excluded.
- PhonePe chat receipts use validated message time, sender and text with the
  notification identity. Reposts retain one payment; separate same-value messages
  remain separate. Multi-message notifications capture each receipt. Reference
  identity and the conservative fallback for absent metadata remain supported.
- The listener recovers supported notifications still visible after reconnect,
  and waits for Dart to register its callback before draining the startup queue.
  Cleared notifications cannot be reconstructed by this scan.
- Supported-app parser outcomes, rejection reasons, callback content and locally
  saved payment keys upload to `payment_notification_diagnostics`. The local
  diagnostic queue is bounded to 5,000 entries per owner. Apply administrator
  retention to cloud diagnostics (recommended 30 days); payment history and its
  upload queue are never pruned by diagnostic retention. Other apps are excluded.
- Administrator-verified `payment_key_aliases` resolve old/new payment keys to the
  retained payment. `superseded_by` preserves original duplicate rows for audit;
  RLS excludes those copies from client reads. SQLite v4 downloads aliases before
  history and merges cached copies without changing immutable upload jobs.

Production reconciliation retained all 999 original rows, marked three verified
PhonePe copies as superseded and added seven aliases. The guarded repair SQL,
original affected rows and diagnostic evidence are retained privately in the
Git-ignored `.rollout-backups/` directory. No sender/amount/time-window heuristic
is used to reconcile transactions.

## PhonePe diagnostic capture (1.0.4)

This build records each PhonePe notification callback in a separate local SQLite
queue and uploads it to `public.phonepe_notification_diagnostics` after payment
uploads. Apply `supabase/migrations/20261213081510_phonepe_notification_diagnostics.sql`
before using this build. Records are accessible only to their authenticated owner;
the old `notification_diagnostics` table stays inaccessible. Signed-out callbacks
are not persisted. Payment parsing, keys, deduplication, history and ingestion are
unchanged. Notifications from other apps are excluded from this diagnostic path.

The vendored 1.4.0 listener snapshots the native `StatusBarNotification` during
`onNotificationPosted`, before its cache can be overwritten. It includes the key,
ID/tag, Android post time, `Notification.when`, extras (including nested bundles),
actions and action extras, flags, channel, group and device model/SDK. Each native
callback gets a random capture ID. Exact delivery retries reuse that ID, while a
new callback remains a separate diagnostic even if its payment key is identical.
The parsed transaction key/outcome is attached for comparison only.

Binary/image content is represented by size/hash/type descriptors rather than
pixels. Unsupported Android objects have an explicit string-only representation;
values longer than 65,536 characters and nesting beyond 12 levels are marked.
PendingIntents expose creator metadata only; their targets are not executed.
Native snapshot failures are recorded explicitly, and diagnostic failures do not
discard payments. Offline diagnostics survive restarts and retry with a lease and
exponential backoff. Metadata contains private PhonePe notification content;
remove investigation records as an administrator when no longer needed.

Compare real receipts and repeats without initiating any payment from the app:

```sql
select captured_at, id, source_id, notification_key, post_time_ms, event_time_ms,
       transaction_key, parse_outcome,
       metadata->'nativeSnapshot'->'notification'->'extras' as extras,
       metadata
from public.phonepe_notification_diagnostics
order by captured_at desc;
```

`event_time_ms` is PhonePe's `Notification.when`; `post_time_ms` is Android's
post time. Compare IDs in extras, action extras and both times across notifications.
The historical December 11 metadata cannot be reconstructed by this build.

Native snapshot checks can run on an isolated, signed-out test target, without
posting notifications or submitting payments:

```sh
cd android
./gradlew app:assembleDebug app:assembleDebugAndroidTest -PphonepeMetadataTest=true
adb install -r ../build/app/outputs/apk/debug/app-debug.apk
adb install -r ../build/app/outputs/apk/androidTest/debug/app-debug-androidTest.apk
adb shell am instrument -w com.example.payment_tracker.metadata_test.test/com.example.payment_tracker.PhonePeMetadataInstrumentation
adb uninstall com.example.payment_tracker.metadata_test.test
adb uninstall com.example.payment_tracker.metadata_test
```

The test target uses a separate package ID and storage, leaving the installed
release app intact. The test checks two 1 ms-apart callbacks, stable event time,
independent extras snapshots, binary descriptors, PhonePe filtering and actual
Flutter method-channel encoding.

## Transaction identity and parsing

- Referenced payments use a bounded SHA-256 key based on the source package and transaction reference. Wording, notification ID, status, and date changes do not create a new transaction.
- Without a reference or validated PhonePe message metadata, identity uses the source package, notification ID, and original post timestamp. Separate same-value receipts remain separate; an exact replay of the occurrence remains idempotent. Reposts with different IDs/times cannot safely be merged without a transaction reference.
- SQL ingestion advances status from unknown/pending to failed/success/reversed without letting delayed pending/failed retries downgrade a success. A reversal is final. The dashboard counts successful incoming payments only.
- The parser rejects outgoing payments, group summaries, recognized promotions/requests, missing/invalid amounts, and conflicting receipt amounts. It uses the original Android post timestamp. Supported formats are covered by regression fixtures; unfamiliar formats should be added as anonymized fixtures.

## React dashboard

```sh
cd react-dashboard
cp .env.local.example .env.local
# Fill in your Supabase URL and publishable/anon key.
npm ci
npm run dev
```

Sign in with the same account used on Android. Reads are protected by database RLS. The dashboard opens on today’s successful payments in India Standard Time. Select **All dates** to browse the complete history, with 25, 50 (default), or 100 payments per page. Search, app, and date filters apply to the full database before pagination. Page summaries and day subtotals describe the current page.

## Verification

```sh
flutter analyze
flutter test
cd react-dashboard
npm ci
npm test
npm run build
```

Flutter tests exercise the parser, real SQLite history/outbox, schema upgrades, offline restart recovery, interrupted multi-page downloads, monotonic status merges, backoff, leases, lost upload responses, account isolation, and actual Dart SDK request/auth-refresh behavior. Dashboard tests use embedded PostgreSQL (PGlite) to execute the actual migration and verify grants, RLS, idempotency, status transitions, invalid input, and legacy-record preservation. These tests never contact the live Supabase database.
