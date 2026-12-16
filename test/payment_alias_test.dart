import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/payment_store.dart';
import 'package:payment_tracker/payment_outbox.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'payment_outbox_test.dart' as fixtures;
import 'payment_history_test.dart' as history;

void main() {
  sqfliteFfiInit();
  late Directory directory;
  late PaymentStore store;
  late String location;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('payment-alias-test');
    location = '${directory.path}/cache.db';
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
  List<Map<String, dynamic>> aliases() => [
    {
      'owner_id': 'owner-a',
      'alias_key': 'old-duplicate',
      'canonical_key': 'canonical',
    },
    {
      'owner_id': 'owner-a',
      'alias_key': 'new-message-key',
      'canonical_key': 'canonical',
    },
  ];
  test(
    'aliases merge persisted receipts and keep pending leases immutable',
    () async {
      await store.enqueue(fixtures.payment(key: 'canonical'));
      await store.enqueue(fixtures.payment(key: 'old-duplicate'));
      final leased = (await store.claim('owner-a', DateTime.now()))!;
      await store.cacheAliases('owner-a', aliases());
      await store.enqueue(fixtures.payment(key: 'new-message-key'));
      expect((await store.readHistory()).total, 1);
      expect((await store.readHistory()).payments.single.pendingUpload, isTrue);
      expect(await store.pendingCount('owner-a'), 3);
      await store.acknowledge(leased);
      final uploaded = <String>[];
      await PaymentOutbox(
        store: store,
        upload: (p) async {
          uploaded.add(p.transactionKey);
        },
      ).drain('owner-a');
      expect(uploaded.toSet(), {'old-duplicate', 'new-message-key'});
      expect(
        (await store.readHistory()).payments.single.pendingUpload,
        isFalse,
      );
      await store.database.close();
      store = await PaymentStore.open(
        factory: databaseFactoryFfi,
        location: location,
      );
      expect((await store.readHistory()).total, 1);
    },
  );
  test('superseded remote rows cannot resurrect a local duplicate', () async {
    await store.enqueue(fixtures.payment(key: 'old-duplicate'));
    await store.cacheAliases('owner-a', aliases());
    await store.cacheRemotePage('owner-a', [
      history.remote(1, key: 'canonical'),
      {...history.remote(2, key: 'old-duplicate'), 'superseded_by': '00000001'},
    ]);
    expect(
      (await store.readHistory()).payments.single.payment.transactionKey,
      'canonical',
    );
    expect(await store.pendingCount('owner-a'), 1);
  });
  test(
    'aliases are owner isolated and cannot be applied after sign out',
    () async {
      await store.enqueue(fixtures.payment(key: 'old-duplicate'));
      await expectLater(
        store.cacheAliases('owner-a', [
          {...aliases().first, 'owner_id': 'owner-b'},
        ]),
        throwsStateError,
      );
      expect(
        (await store.readHistory()).payments.single.payment.transactionKey,
        'old-duplicate',
      );
      await store.clearSession();
      expect(await store.cacheAliases('owner-a', aliases()), isFalse);
    },
  );
  test('v3 upgrade preserves sessions, diagnostic jobs and payments', () async {
    await store.enqueue(fixtures.payment(key: 'old-duplicate'));
    await store.enqueueDiagnostic({
      'id': 'callback',
      'package_name': 'com.phonepe.app',
    });
    await store.database.execute('DROP TABLE payment_key_aliases');
    await store.database.setVersion(3);
    await store.database.close();
    store = await PaymentStore.open(
      factory: databaseFactoryFfi,
      location: location,
    );
    expect(await store.ownerId, 'owner-a');
    expect(await store.pendingCount('owner-a'), 1);
    expect(
      (await store.claimDiagnostic('owner-a', DateTime.now()))!['id'],
      'callback',
    );
    await store.cacheAliases('owner-a', aliases());
    expect(
      (await store.readHistory()).payments.single.payment.transactionKey,
      'canonical',
    );
  });
}
