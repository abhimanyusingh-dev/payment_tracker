# Payment capture fix rollout

Implemented and installed Payment Tracker 1.0.5+6 on the connected Android phone
on 15 December 2026. The update preserves the existing package, account and data.

The update fixes Google Pay Business receipt rejection caused by its explanatory
bank-settlement sentence, identifies PhonePe chat receipts using stable message
metadata, parses individual receipts from multi-message notifications, captures
supported-app parser diagnostics, and repairs startup/reconnect delivery ordering.
Reference identity and conservative fallback behavior remain supported.

Production schema migration `payment_capture_reliability` was applied on
15 December. Three verified duplicate copies were marked as superseded while
retaining all original rows. Seven administrator-verified key aliases resolve
old/new keys to canonical payments. Android SQLite v4 merges aliases into cached
history without mutating pending upload jobs. RLS hides superseded copies from
client reads, including the existing dashboard.

Verification completed:

- 89 Flutter tests passed; Flutter analysis reported no issues.
- 17 dashboard/database tests passed; dashboard production build passed.
- Android release build and isolated native snapshot/codec instrumentation passed.
- All seven production aliases were verified through authenticated ingestion
  inside a rolled-back transaction; no test payments were retained.
- On 16 December, production diagnostics confirmed a subsequent PhonePe receipt
  was saved/uploaded and non-payment GPay Business/Paytm callbacks were rejected.
- `git diff --check` passed. Private configuration, backups and receipt evidence
  remain outside the source changes.

Follow-up validation: observe the next genuine Google Pay Business customer
receipt. Its actual receipt templates are covered by regression fixtures, but
only promotional/empty GPay callbacks have arrived in the new diagnostics so far.
This observation does not block committing the implementation.

Historical Google Pay Business backfill was not performed. Receipt browsing was
stopped after the user questioned that expanded scope. It is a separate recovery
operation; no bank-settlement totals or synthetic payments were added.

Cloud diagnostic retention remains an administrator operation, documented with
30 days recommended retention. The local diagnostic queue is capped at 5,000
entries per owner; payment history and pending payment jobs are not pruned.
