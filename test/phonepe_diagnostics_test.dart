import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_notification_listener/flutter_notification_listener.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/payment_notification.dart';
import 'package:payment_tracker/payment_store.dart';
import 'package:payment_tracker/phonepe_diagnostics.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'payment_outbox_test.dart' as fixtures;

NotificationEvent event({
  String id = 'delivery-a',
  int timestamp = 1796966083464,
  String package = 'com.phonepe.app',
  String text = 'sent ₹360 to you.',
}) => NotificationEvent.fromMap({
  '_id': '0ed363e65fbe2',
  'key': 'same-android-key',
  'id': 7,
  'package_name': package,
  'title': 'Dipak Ram: Dipak Ram',
  'text': text,
  'timestamp': timestamp,
  'largeIcon': Uint8List.fromList([1, 2, 3]),
  'phonepeMetadata': {
    'captureId': id,
    'postTime': timestamp,
    'key': 'same-android-key',
    'notification': {
      'when': 1796966083000,
      'extras': {
        'provider.event': 'payment-123',
        'nested': {'sequence': 7},
      },
    },
  },
});

void main() {
  sqfliteFfiInit();
  test(
    'captures when, all extras and callback without changing parsed identity',
    () {
      final notification = event();
      final before = PaymentNotificationParser.tryParse(notification)!.toMap();
      final record = phonePeDiagnostic(notification)!;
      expect(record['id'], 'delivery-a');
      expect(record['post_time_ms'], 1796966083464);
      expect(record['event_time_ms'], 1796966083000);
      expect(
        record['transaction_key'],
        'v2:c66fa7a87cb60012883d4f10a2a5f46c076a73a7c9ab9733e050a19c53a0d75d',
      );
      final metadata = record['metadata'] as Map;
      expect(
        (metadata['nativeSnapshot']
            as Map)['notification']['extras']['provider.event'],
        'payment-123',
      );
      expect(
        (metadata['callback'] as Map)['largeIcon']['omitted'],
        'binary_payload',
      );
      expect(
        (metadata['callback'] as Map).containsKey('phonepeMetadata'),
        isFalse,
      );
      expect(PaymentNotificationParser.tryParse(notification)!.toMap(), before);
      expect(notification.raw!['phonepeMetadata'], isNotNull);
    },
  );

  test('only PhonePe is recorded, including rejected notifications', () {
    expect(phonePeDiagnostic(event(package: 'com.whatsapp')), isNull);
    expect(
      phonePeDiagnostic(event(text: 'Check your offer'))!['parse_outcome'],
      'rejected',
    );
  });

  test('old plugins leave an explicit missing snapshot marker', () {
    final record = phonePeDiagnostic(
      NotificationEvent(packageName: 'com.phonepe.app'),
    )!;
    expect(
      record['metadata']['nativeSnapshot']['captureError'],
      'native_snapshot_missing',
    );
    expect(record['event_time_ms'], isNull);
  });

  late Directory directory;
  late PaymentStore store;
  late String location;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('phonepe-diagnostics');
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

  test(
    'each delivery survives restart, even identical payment keys, without changing history',
    () async {
      await store.enqueue(fixtures.payment());
      await store.enqueueDiagnostic(phonePeDiagnostic(event())!);
      await store.enqueueDiagnostic(
        phonePeDiagnostic(event(id: 'delivery-b'))!,
      );
      await store.enqueueDiagnostic(
        phonePeDiagnostic(event(id: 'delivery-c', timestamp: 1796966083465))!,
      );
      await store.database.close();
      store = await PaymentStore.open(
        factory: databaseFactoryFfi,
        location: location,
      );
      final uploaded = <Map<String, dynamic>>[];
      await PhonePeDiagnosticOutbox(
        store: store,
        upload: (record) async => uploaded.add(record),
      ).drain('owner-a');
      expect(uploaded.map((r) => r['id']).toSet().length, 3);
      expect(uploaded[0]['transaction_key'], uploaded[1]['transaction_key']);
      expect(
        uploaded[2]['transaction_key'],
        isNot(uploaded[0]['transaction_key']),
      );
      expect((await store.readHistory()).total, 1);
      expect(await store.pendingCount('owner-a'), 1);
    },
  );

  test(
    'failed uploads retain delivery ID, back off and isolate owners and claims',
    () async {
      await store.enqueueDiagnostic(phonePeDiagnostic(event())!);
      var now = DateTime.utc(2026, 12, 13);
      final ids = <String>[];
      var fail = true;
      final outbox = PhonePeDiagnosticOutbox(
        store: store,
        clock: () => now,
        upload: (record) async {
          ids.add(record['id'] as String);
          if (fail) throw const SocketException('lost response');
        },
      );
      await outbox.drain('owner-a');
      await outbox.drain('owner-a');
      expect(ids, ['delivery-a']);
      await store.activateSession(fixtures.session('owner-b'));
      now = now.add(const Duration(seconds: 6));
      await outbox.drain('owner-b');
      expect(ids.length, 1);
      await store.activateSession(fixtures.session('owner-a'));
      final jobs = await Future.wait([
        store.claimDiagnostic('owner-a', now),
        store.claimDiagnostic('owner-a', now),
      ]);
      expect(jobs.whereType<Map>().length, 1);
      now = now.add(const Duration(minutes: 3));
      fail = false;
      await outbox.drain('owner-a');
      expect(ids, ['delivery-a', 'delivery-a']);
      expect(await store.claimDiagnostic('owner-a', now), isNull);
    },
  );

  test('v2 upgrade preserves session and pending payments', () async {
    await store.enqueue(fixtures.payment());
    await store.database.execute('DROP TABLE phonepe_diagnostic_outbox');
    await store.database.execute('PRAGMA user_version = 2');
    await store.database.close();
    store = await PaymentStore.open(
      factory: databaseFactoryFfi,
      location: location,
    );
    expect(await store.ownerId, 'owner-a');
    expect((await store.readHistory()).total, 1);
    expect(await store.pendingCount('owner-a'), 1);
    expect(await store.enqueueDiagnostic(phonePeDiagnostic(event())!), isTrue);
  });
}
