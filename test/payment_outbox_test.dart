import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/payment_notification.dart';
import 'package:payment_tracker/payment_outbox.dart';
import 'package:payment_tracker/payment_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Session session(String owner) => Session(
  accessToken: 'test-token',
  tokenType: 'bearer',
  user: User(
    id: owner,
    appMetadata: {},
    userMetadata: {},
    aud: 'authenticated',
    createdAt: '2026-12-10T00:00:00Z',
  ),
);
PaymentNotification payment({
  String key = 'v2:first',
  PaymentStatus status = PaymentStatus.success,
}) => PaymentNotification(
  transactionKey: key,
  sourceId: 'reused',
  packageName: 'com.phonepe.app',
  appName: 'PhonePe',
  receivedAt: DateTime.utc(2026, 12, 10),
  rawTitle: 'Payment received',
  rawBody: '₹100 received',
  rawText: '₹100 received',
  direction: PaymentDirection.incoming,
  status: status,
  amount: 100,
  currency: 'INR',
);

void main() {
  sqfliteFfiInit();
  late Directory directory;
  late PaymentStore store;
  late String location;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('payment-outbox-test');
    location = '${directory.path}/outbox.db';
    store = await PaymentStore.open(
      factory: databaseFactoryFfi,
      location: location,
    );
    await store.activateSession(session('owner-a'));
  });
  tearDown(() async {
    await store.database.close();
    await directory.delete(recursive: true);
  });

  test(
    'offline capture survives restart and retries until acknowledged',
    () async {
      await store.enqueue(payment());
      await store.database.close();
      store = await PaymentStore.open(
        factory: databaseFactoryFfi,
        location: location,
      );
      var now = DateTime.utc(2026, 12, 10);
      var online = false;
      var uploads = 0;
      final worker = PaymentOutbox(
        store: store,
        clock: () => now,
        upload: (_) async {
          uploads++;
          if (!online) {
            throw const SocketException('offline');
          }
        },
      );
      await worker.drain('owner-a');
      expect(await store.pendingCount('owner-a'), 1);
      online = true;
      await worker.drain('owner-a');
      expect(uploads, 1, reason: 'backoff must prevent immediate retry');
      now = now.add(const Duration(seconds: 6));
      await worker.drain('owner-a');
      expect(uploads, 2);
      expect(await store.pendingCount('owner-a'), 0);
    },
  );

  test(
    'failed acknowledgement preserves payment for an idempotent retry',
    () async {
      await store.enqueue(payment());
      var now = DateTime.utc(2026, 12, 10);
      final committed = <String>{};
      var first = true;
      final worker = PaymentOutbox(
        store: store,
        clock: () => now,
        upload: (p) async {
          committed.add(p.transactionKey);
          if (first) {
            first = false;
            throw const SocketException('response lost');
          }
        },
      );
      await worker.drain('owner-a');
      expect(await store.pendingCount('owner-a'), 1);
      now = now.add(const Duration(seconds: 6));
      await worker.drain('owner-a');
      expect(committed.length, 1);
      expect(await store.pendingCount('owner-a'), 0);
    },
  );

  test(
    'acknowledging an older job cannot delete a newer status update',
    () async {
      await store.enqueue(payment(status: PaymentStatus.pending));
      final job = (await store.claim('owner-a', DateTime.now()))!;
      await store.enqueue(payment(status: PaymentStatus.success));
      await store.acknowledge(job);
      expect(await store.pendingCount('owner-a'), 1);
      expect(
        (await store.claim('owner-a', DateTime.now()))!.payment.status,
        PaymentStatus.success,
      );
    },
  );

  test('leases recover after worker termination', () async {
    await store.enqueue(payment());
    final now = DateTime.now();
    final job = (await store.claim('owner-a', now))!;
    expect(await store.claim('owner-a', now), isNull);
    expect(
      (await store.claim('owner-a', now.add(const Duration(minutes: 3))))!.id,
      job.id,
    );
  });

  test('concurrent claims cannot take the same job', () async {
    await store.enqueue(payment());
    final jobs = await Future.wait([
      store.claim('owner-a', DateTime.now()),
      store.claim('owner-a', DateTime.now()),
    ]);
    expect(jobs.whereType<PendingPayment>().length, 1);
  });

  test(
    'sign-out stops capture and cannot be undone by late token persistence',
    () async {
      final oldSession = (await store.readSession())!;
      await store.clearSession();
      await store.persistSession(oldSession);
      expect(await store.ownerId, isNull);
      expect(await store.enqueue(payment()), isFalse);
    },
  );

  test('queued payments cannot be uploaded under another account', () async {
    await store.enqueue(payment());
    await store.activateSession(session('owner-b'));
    var uploaded = false;
    await PaymentOutbox(
      store: store,
      upload: (_) async {
        uploaded = true;
      },
    ).drain('owner-b');
    expect(uploaded, isFalse);
    expect(await store.pendingCount('owner-a'), 1);
    await store.activateSession(session('owner-a'));
    await PaymentOutbox(
      store: store,
      upload: (_) async {
        uploaded = true;
      },
    ).drain('owner-a');
    expect(uploaded, isTrue);
  });
  test(
    'independent database connections serialize claims and observe sign-out',
    () async {
      final other = await PaymentStore.open(
        factory: databaseFactoryFfi,
        location: location,
        singleInstance: false,
      );
      try {
        await store.enqueue(payment());
        final jobs = await Future.wait([
          store.claim('owner-a', DateTime.now()),
          other.claim('owner-a', DateTime.now()),
        ]);
        expect(jobs.whereType<PendingPayment>().length, 1);
        await other.clearSession();
        expect(await store.ownerId, isNull);
        expect(await store.enqueue(payment()), isFalse);
      } finally {
        await other.database.close();
      }
    },
  );

  test('stale engine sign-out cannot erase a newer account session', () async {
    final oldSession = (await store.readSession())!;
    await store.activateSession(session('owner-b'));
    await store.clearSessionIfMatches(oldSession);
    expect(await store.ownerId, 'owner-b');
  });
}
