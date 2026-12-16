import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:supabase_flutter/supabase_flutter.dart';

import 'payment_notification.dart';
import 'payment_store.dart';
import 'payment_outbox.dart';
import 'payment_history_sync.dart';
import 'phonepe_diagnostics.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';
import 'supabase_settings.dart';

class PaymentBackendClient {
  PaymentBackendClient._();
  static final PaymentBackendClient instance = PaymentBackendClient._();
  Future<void>? _initializing;
  Future<void>? _flushing;
  Future<void>? _historySyncing;
  Timer? _retryTimer;

  Future<void> initialize() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    await Supabase.initialize(
      url: supabaseUrl,
      publishableKey: supabaseAnonKey,
      authOptions: FlutterAuthClientOptions(
        localStorage: PaymentSessionStorage(),
        // Expired sessions must attempt refresh rather than clear the local
        // login immediately, so saved history stays accessible while offline.
        autoRefreshToken: true,
        detectSessionInUri: false,
      ),
    );
    _retryTimer ??= Timer.periodic(const Duration(seconds: 15), (_) {
      unawaited(flush());
    });
    unawaited(flush());
  }

  Future<void> signIn(String email, String password) async {
    await initialize();
    final result = await Supabase.instance.client.auth.signInWithPassword(
      email: email.trim(),
      password: password,
    );
    if (result.session == null) {
      throw const AuthException('Sign-in did not return a session.');
    }
    await (await PaymentStore.instance).activateSession(result.session!);
    unawaited(flush());
  }

  Future<void> signOut() async {
    // Clear capture ownership first, even when the device is offline.
    await (await PaymentStore.instance).clearSession();
    try {
      await Supabase.instance.client.auth
          .signOut(scope: SignOutScope.local)
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      developer.log(
        'Signed out locally; remote sign-out was unavailable',
        name: 'PaymentTracker',
      );
    }
  }

  Future<int> pendingCount() async {
    final store = await PaymentStore.instance;
    final owner = await store.ownerId;
    return owner == null ? 0 : store.pendingCount(owner);
  }

  Future<bool> savePayment(
    PaymentNotification payment, {
    bool background = false,
  }) async {
    // Commit before any network initialization, refresh, or upload.
    final store = await PaymentStore.instance;
    if (!await store.enqueue(payment)) {
      return false;
    }
    try {
      await initialize();
      unawaited(flush());
    } catch (_) {
      developer.log(
        'Payment queued; synchronization will resume on restart',
        name: 'PaymentTracker',
      );
    }
    return true;
  }

  Future<void> capturePaymentDiagnostic(
    NotificationEvent event, {
    List<String> savedKeys = const [],
  }) async {
    if (!isSupabaseConfigured ||
        !PaymentNotificationParser.supportsPackage(event.packageName)) {
      return;
    }
    try {
      final record = paymentDiagnostic(event, savedKeys: savedKeys);
      if (record == null) return;
      final store = await PaymentStore.instance;
      if (!await store.enqueueDiagnostic(record)) return;
      await initialize();
      unawaited(flush());
    } catch (_) {
      // Diagnostics must never interrupt or discard a payment.
      developer.log(
        'Payment diagnostic capture deferred',
        name: 'PaymentTracker',
      );
    }
  }

  Future<void> flush() {
    final active = _flushing;
    if (active != null) {
      return active;
    }
    final future = _flush();
    _flushing = future;
    return future.whenComplete(() {
      _flushing = null;
    });
  }

  Future<void> _flush() async {
    // Called only after initialization, including in a headless Flutter engine.
    try {
      final store = await PaymentStore.instance;
      final session = await _recoverOwnerSession(store);
      if (session == null) return;
      final client = Supabase.instance.client;
      await PaymentOutbox(
        store: store,
        upload: (payment) async {
          if (client.auth.currentUser?.id != session.user.id ||
              await store.ownerId != session.user.id) {
            throw StateError('Payment account changed');
          }
          final result = await client
              .rpc(
                'ingest_payment',
                params: {'p_payment': payment.toBackendPayload()},
              )
              .setHeader('Authorization', 'Bearer ${session.accessToken}')
              .timeout(const Duration(seconds: 30));
          if (result is! String || result.isEmpty) {
            throw StateError('Missing ingestion acknowledgement');
          }
        },
      ).drain(session.user.id);
      await PhonePeDiagnosticOutbox(
        store: store,
        upload: (record) async {
          if (client.auth.currentUser?.id != session.user.id ||
              await store.ownerId != session.user.id) {
            throw StateError('Diagnostic account changed');
          }
          await client
              .from('payment_notification_diagnostics')
              .upsert(record, onConflict: 'owner_id,id', ignoreDuplicates: true)
              .setHeader('Authorization', 'Bearer ${session.accessToken}')
              .timeout(const Duration(seconds: 15));
        },
      ).drain(session.user.id);
    } catch (_) {
      // Authentication/network/storage failures never discard queued payments.
      developer.log('Payment synchronization deferred', name: 'PaymentTracker');
    }
  }

  Future<Session?> _recoverOwnerSession(PaymentStore store) async {
    final persisted = await store.readSession();
    if (persisted == null) return null;
    final session = Session.fromJson(
      jsonDecode(persisted) as Map<String, dynamic>,
    );
    if (session == null) return null;
    final client = Supabase.instance.client;
    if (client.auth.currentSession?.accessToken != session.accessToken ||
        session.isExpired) {
      await client.auth
          .recoverSession(persisted)
          .timeout(const Duration(seconds: 30));
    }
    if (await store.ownerId != session.user.id ||
        client.auth.currentUser?.id != session.user.id) {
      return null;
    }
    return client.auth.currentSession;
  }

  Future<void> syncHistory() => _historySyncing ??= _syncHistory().whenComplete(
    () => _historySyncing = null,
  );

  Future<void> _syncHistory() async {
    await initialize();
    await flush();
    final store = await PaymentStore.instance;
    final session = await _recoverOwnerSession(store);
    if (session == null) throw StateError('Sign in to sync payment history');
    final client = Supabase.instance.client;
    await fetchAndCachePaymentAliases(client, session, store);
    await PaymentHistorySync(
      store: store,
      fetchPage: (owner, afterId, limit) async {
        return fetchSupabasePaymentPage(client, session, owner, afterId, limit);
      },
    ).pull(session.user.id);
  }

  Future<void> logServiceHealth({
    required String outcome,
    String? reason,
    bool background = false,
  }) async {
    developer.log('Listener service: $outcome', name: 'PaymentTracker');
  }
}
