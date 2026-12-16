# Local payment capture extensions

Based on upstream flutter_notification_listener 1.4.0 (Apache-2.0).

`NotificationEvent.fromSbn` retains the Android post time and notification key,
adds a callback capture ID, tag and event time, and exposes codec-safe PhonePe
`receiptMessages` (message time, sender and text) for stable payment identity.
The separate `phonepeMetadata` snapshot retains the callback's original extras
and action metadata before the service cache can be replaced by another update.
Binary/image content uses descriptors; unsupported objects, excessive nesting
and oversized values are marked. PendingIntent targets are never executed.

The service delivers only supported payment-app callbacks. On listener connection
it recovers still-visible notifications through the same delivery path. Recovery
preserves original post times and labels callbacks as `active_recovery`.
Disconnection requests a rebind. Cleared notifications cannot be recovered.

Native callbacks stay queued until Dart has installed its channel handler and
registered its callback. A readiness probe also handles a UI engine initialized
before the service binds. Callback contents are excluded from native debug logs.
The native queue remains in memory; the application's SQLite history and upload
outbox become durable after Dart commits a parsed payment.

Keep these changes when upgrading upstream. Regression coverage includes native
snapshot/codec instrumentation and Dart callback-registration ordering tests.
