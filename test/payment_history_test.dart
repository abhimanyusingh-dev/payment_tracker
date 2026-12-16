import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/payment_history_controller.dart';
import 'package:payment_tracker/payment_history_sync.dart';
import 'package:payment_tracker/payment_notification.dart';
import 'package:payment_tracker/payment_outbox.dart';
import 'package:payment_tracker/payment_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'payment_outbox_test.dart' as fixtures;

Map<String, dynamic> remote(
  int number, {
  String owner = 'owner-a',
  String? key,
  PaymentStatus status = PaymentStatus.success,
  bool legacy = false,
}) => {
  'id': number.toString().padLeft(8, '0'),
  'owner_id': owner,
  'transaction_key': legacy ? null : key ?? 'remote-key-$number',
  'source_id': 'reused',
  'package_name': 'com.phonepe.app',
  'app_name': 'PhonePe',
  'timestamp': DateTime.utc(
    2026,
    12,
    10,
  ).subtract(Duration(minutes: number)).toIso8601String(),
  'amount': '100.25',
  'received': true,
  'status': status.name,
  'currency': 'INR',
  'raw_title': 'Payment received',
  'raw_body': 'Received ₹100.25',
  'payee_name': 'Test sender',
  'upi_id': 'sender@example',
  'reference_id': '123456789012',
};

void main() {
  sqfliteFfiInit();
  late Directory directory;
  late PaymentStore store;
  late String location;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('payment-history-test');
    location = '${directory.path}/history.db';
    store = await PaymentStore.open(
      factory: databaseFactoryFfi,
      location: location,
    );
    await store.activateSession(fixtures.session('owner-a'));
  });
  tearDown(() async {
    await store.database.close();
    await directory.delete(recursive: true);
  });
  Future<void> restart() async {
    await store.database.close();
    store = await PaymentStore.open(
      factory: databaseFactoryFfi,
      location: location,
    );
  }

  test(
    'captured and acknowledged payments remain visible after restart',
    () async {
      await store.enqueue(fixtures.payment());
      var history = await store.readHistory();
      expect(history.total, 1);
      expect(history.payments.single.pendingUpload, isTrue);
      await PaymentOutbox(store: store, upload: (_) async {}).drain('owner-a');
      await restart();
      history = await store.readHistory();
      expect(history.total, 1);
      expect(history.payments.single.payment.amount, 100);
      expect(history.payments.single.pendingUpload, isFalse);
      expect(await store.pendingCount('owner-a'), 0);
    },
  );

  test('history and queue commit atomically when storage fails', () async {
    await store.database.execute(
      "CREATE TRIGGER reject_history BEFORE INSERT ON payment_history BEGIN SELECT RAISE(ABORT, 'storage failure'); END",
    );
    await expectLater(
      store.enqueue(fixtures.payment()),
      throwsA(isA<DatabaseException>()),
    );
    expect(await store.pendingCount('owner-a'), 0);
    expect((await store.readHistory()).total, 0);
  });

  test('old job acknowledgement cannot hide a newer pending status', () async {
    await store.enqueue(fixtures.payment(status: PaymentStatus.pending));
    final old = (await store.claim('owner-a', DateTime.now()))!;
    await store.enqueue(fixtures.payment(status: PaymentStatus.success));
    await store.acknowledge(old);
    var saved = (await store.readHistory()).payments.single;
    expect(saved.payment.status, PaymentStatus.success);
    expect(saved.pendingUpload, isTrue);
    await PaymentOutbox(store: store, upload: (_) async {}).drain('owner-a');
    saved = (await store.readHistory()).payments.single;
    expect(saved.payment.status, PaymentStatus.success);
    expect(saved.pendingUpload, isFalse);
  });

  test(
    'all remote pages and legacy rows are cached without enqueuing uploads',
    () async {
      final records = List.generate(1003, (i) => remote(i + 1, legacy: i < 18));
      final cursors = <String?>[];
      final worker = PaymentHistorySync(
        store: store,
        fetchPage: (owner, cursor, limit) async {
          expect(owner, 'owner-a');
          cursors.add(cursor);
          return records
              .where(
                (row) =>
                    cursor == null ||
                    (row['id'] as String).compareTo(cursor) > 0,
              )
              .take(limit)
              .toList();
        },
      );
      await worker.pull('owner-a');
      expect(cursors.length, 5);
      await worker.pull('owner-a');
      await restart();
      final history = await store.readHistory(limit: 2000);
      expect(history.total, 1003);
      expect(history.payments.length, 1003);
      expect(
        history.payments
            .map((row) => row.payment.transactionKey)
            .toSet()
            .length,
        1003,
      );
      expect(
        history.payments
            .where((row) => row.payment.transactionKey.startsWith('remote:'))
            .length,
        18,
      );
      expect(history.payments.first.payment.amount, 100.25);
      expect(history.payments.first.payment.counterparty, 'Test sender');
      expect(history.lastSyncedAt, isNotNull);
      expect(await store.pendingCount('owner-a'), 0);
    },
  );

  test(
    'interrupted download retains committed pages and retries without duplicates',
    () async {
      final now = DateTime.utc(2026, 12, 9);
      await store.completeHistorySync('owner-a', now);
      final worker = PaymentHistorySync(
        store: store,
        pageSize: 2,
        fetchPage: (_, cursor, limit) async {
          if (cursor != null) throw const SocketException('offline');
          return [remote(1), remote(2)];
        },
      );
      await expectLater(
        worker.pull('owner-a'),
        throwsA(isA<SocketException>()),
      );
      await restart();
      expect((await store.readHistory()).total, 2);
      expect((await store.readHistory()).lastSyncedAt, now);
      await PaymentHistorySync(
        store: store,
        fetchPage: (_, cursor, limit) async => [
          remote(1),
          remote(2),
          remote(3),
        ],
      ).pull('owner-a');
      expect((await store.readHistory()).total, 3);
      expect((await store.readHistory()).lastSyncedAt!.isAfter(now), isTrue);
    },
  );

  test(
    'stale downloads never downgrade local success or lose queued work',
    () async {
      await store.enqueue(fixtures.payment());
      await store.cacheRemotePage('owner-a', [
        remote(1, key: 'v2:first', status: PaymentStatus.pending),
      ]);
      var history = await store.readHistory();
      expect(history.total, 1);
      expect(history.payments.single.payment.status, PaymentStatus.success);
      expect(history.payments.single.pendingUpload, isTrue);
      await store.cacheRemotePage('owner-a', [
        remote(1, key: 'v2:first', status: PaymentStatus.reversed),
      ]);
      await store.enqueue(fixtures.payment(status: PaymentStatus.pending));
      history = await store.readHistory();
      expect(history.payments.single.payment.status, PaymentStatus.reversed);
      expect(await store.pendingCount('owner-a'), 2);
    },
  );

  test(
    'downloaded receipts merge with the local transaction and preserve the original time',
    () async {
      await store.enqueue(fixtures.payment());
      await store.cacheRemotePage('owner-a', [remote(1, key: 'v2:first')]);
      final history = await store.readHistory();
      expect(history.total, 1);
      expect(
        history.payments.single.payment.receivedAt,
        DateTime.utc(2026, 12, 9, 23, 59),
      );
      expect(history.payments.single.payment.counterparty, 'Test sender');
      expect(history.payments.single.pendingUpload, isTrue);
    },
  );

  test(
    'capture from another SQLite engine remains visible during a download',
    () async {
      final other = await PaymentStore.open(
        factory: databaseFactoryFfi,
        location: location,
        singleInstance: false,
      );
      try {
        await PaymentHistorySync(
          store: store,
          fetchPage: (_, cursor, limit) async {
            await other.enqueue(fixtures.payment());
            return [remote(1)];
          },
        ).pull('owner-a');
        expect((await store.readHistory()).total, 2);
        expect(await store.pendingCount('owner-a'), 1);
      } finally {
        await other.database.close();
      }
    },
  );

  test(
    'owner changes stop downloads and cached accounts stay isolated',
    () async {
      await store.cacheRemotePage('owner-a', [remote(1)]);
      await expectLater(
        PaymentHistorySync(
          store: store,
          fetchPage: (_, cursor, limit) async {
            await store.activateSession(fixtures.session('owner-b'));
            return [remote(2)];
          },
        ).pull('owner-a'),
        throwsStateError,
      );
      expect((await store.readHistory()).total, 0);
      expect(await store.cacheRemotePage('owner-a', [remote(3)]), isFalse);
      await store.clearSession();
      expect((await store.readHistory()).ownerId, isNull);
      await store.activateSession(fixtures.session('owner-a'));
      expect((await store.readHistory()).total, 1);
    },
  );

  test(
    'foreign or malformed records roll back an entire downloaded page',
    () async {
      await expectLater(
        store.cacheRemotePage('owner-a', [
          remote(1),
          remote(2, owner: 'owner-b'),
        ]),
        throwsStateError,
      );
      expect((await store.readHistory()).total, 0);
      await expectLater(
        store.cacheRemotePage('owner-a', [
          remote(1),
          {...remote(2), 'timestamp': 'invalid'},
        ]),
        throwsFormatException,
      );
      expect((await store.readHistory()).total, 0);
    },
  );

  test('a repeated cursor fails instead of looping forever', () async {
    var calls = 0;
    await expectLater(
      PaymentHistorySync(
        store: store,
        pageSize: 1,
        fetchPage: (_, cursor, limit) async {
          calls++;
          return [remote(1)];
        },
      ).pull('owner-a'),
      throwsStateError,
    );
    expect(calls, 2);
    expect((await store.readHistory()).lastSyncedAt, isNull);
  });

  test(
    'controller shows cached payments before network completes and after offline restart',
    () async {
      await store.enqueue(fixtures.payment());
      final network = Completer<void>();
      var controller = PaymentHistoryController(
        store: store,
        synchronize: () => network.future,
      );
      await controller.reload();
      final syncing = controller.sync();
      expect(controller.history.total, 1);
      expect(controller.syncing, isTrue);
      network.completeError(const SocketException('offline'));
      await syncing;
      expect(controller.syncError, contains('offline'));
      expect(controller.history.total, 1);
      controller.dispose();
      await restart();
      controller = PaymentHistoryController(
        store: store,
        synchronize: () async {},
      );
      await controller.reload();
      expect(controller.history.payments.single.payment.amount, 100);
      controller.dispose();
    },
  );

  test(
    'controller paginates locally and refreshes pending badges after upload',
    () async {
      await store.cacheRemotePage(
        'owner-a',
        List.generate(130, (i) => remote(i + 1)),
      );
      await store.enqueue(fixtures.payment());
      final controller = PaymentHistoryController(
        store: store,
        synchronize: () async {
          await PaymentOutbox(
            store: store,
            upload: (_) async {},
          ).drain('owner-a');
        },
      );
      await controller.reload();
      expect(controller.history.payments.length, 50);
      expect(controller.history.total, 131);
      expect(controller.history.payments.first.pendingUpload, isTrue);
      await controller.loadMore();
      expect(controller.history.payments.length, 100);
      await controller.loadMore();
      expect(controller.history.payments.length, 131);
      expect(controller.hasMore, isFalse);
      await controller.sync();
      expect(controller.history.payments.first.pendingUpload, isFalse);
      controller.dispose();
    },
  );

  test(
    'controller deduplicates concurrent sync and allows disposal in flight',
    () async {
      final network = Completer<void>();
      var calls = 0;
      final controller = PaymentHistoryController(
        store: store,
        synchronize: () {
          calls++;
          return network.future;
        },
      );
      final first = controller.sync();
      final second = controller.sync();
      expect(calls, 1);
      controller.dispose();
      network.complete();
      await Future.wait([first, second]);
    },
  );

  test(
    'upgrading SQLite v1 preserves sessions and pending jobs in visible history',
    () async {
      await store.database.close();
      await databaseFactoryFfi.deleteDatabase(location);
      final old = await databaseFactoryFfi.openDatabase(
        location,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE app_session (id INTEGER PRIMARY KEY, owner_id TEXT NOT NULL, session_json TEXT NOT NULL)',
            );
            await db.execute(
              'CREATE TABLE payment_outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, owner_id TEXT NOT NULL, fingerprint TEXT NOT NULL, payment_json TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER NOT NULL DEFAULT 0, lease_until INTEGER NOT NULL DEFAULT 0, UNIQUE(owner_id, fingerprint))',
            );
          },
        ),
      );
      final persistedSession = jsonEncode(fixtures.session('owner-a').toJson());
      await old.insert('app_session', {
        'id': 1,
        'owner_id': 'owner-a',
        'session_json': persistedSession,
      });
      for (final status in [PaymentStatus.pending, PaymentStatus.success]) {
        await old.insert('payment_outbox', {
          'owner_id': 'owner-a',
          'fingerprint': status.name,
          'payment_json': jsonEncode(fixtures.payment(status: status).toMap()),
          'attempts': 3,
        });
      }
      await old.close();
      store = await PaymentStore.open(
        factory: databaseFactoryFfi,
        location: location,
      );
      expect(await store.readSession(), persistedSession);
      expect(await store.pendingCount('owner-a'), 2);
      final history = await store.readHistory();
      expect(history.total, 1);
      expect(history.payments.single.payment.status, PaymentStatus.success);
      expect(history.payments.single.pendingUpload, isTrue);
      expect((await store.claim('owner-a', DateTime.now()))!.attempts, 3);
    },
  );
}
