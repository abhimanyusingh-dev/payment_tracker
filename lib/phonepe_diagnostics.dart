import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';

import 'payment_notification.dart';
import 'payment_store.dart';

/// A delivery record, deliberately independent of payment identity/deduplication.
Map<String, dynamic>? phonePeDiagnostic(NotificationEvent event) {
  if (event.packageName != 'com.phonepe.app') return null;
  return paymentDiagnostic(event);
}

Map<String, dynamic>? paymentDiagnostic(
  NotificationEvent event, {
  List<String> savedKeys = const [],
}) {
  if (!PaymentNotificationParser.supportsPackage(event.packageName)) {
    return null;
  }
  final raw = Map<dynamic, dynamic>.from(
    event.raw ??
        {
          'package_name': event.packageName,
          'title': event.title,
          'text': event.text,
          'timestamp': event.timestamp,
          '_id': event.uniqueId,
          'key': event.key,
        },
  );
  final native = raw.remove('phonepeMetadata');
  final snapshot = native is Map ? native : const <String, dynamic>{};
  PaymentNotification? payment;
  final reasons = <String>[];
  var payments = <PaymentNotification>[];
  var parseOutcome = 'rejected';
  try {
    payments = PaymentNotificationParser.parseAll(event, logger: reasons.add);
    if (payments.isNotEmpty) {
      payment = payments.last;
      parseOutcome = 'accepted';
    }
  } catch (_) {
    parseOutcome = 'error';
  }
  final metadata = <String, dynamic>{
    'schemaVersion': 1,
    'nativeSnapshot': jsonSafeMetadata(
      native ?? {'captureError': 'native_snapshot_missing'},
    ),
    'callback': jsonSafeMetadata(raw),
    'dartReceivedAt': event.createAt?.toUtc().toIso8601String(),
    'parser': {
      'outcome': parseOutcome,
      'amount': payment?.amount,
      'status': payment?.status.name,
      'transactionId': payment?.transactionId,
      'referenceId': payment?.referenceId,
      'reasons': reasons,
      'transactionKeys': payments.map((p) => p.transactionKey).toList(),
      'savedLocally': savedKeys,
    },
  };
  // UUID supplied by the native callback. An old plugin still produces a useful
  // record with an explicit missing-snapshot marker and its own delivery ID.
  final id =
      snapshot['captureId']?.toString() ??
      raw['captureId']?.toString() ??
      List.generate(
        24,
        (_) => Random.secure().nextInt(256),
      ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  return {
    'id': id,
    'captured_at': DateTime.now().toUtc().toIso8601String(),
    'package_name': event.packageName,
    'source_id': event.uniqueId,
    'notification_key': event.key,
    'post_time_ms': event.timestamp,
    'event_time_ms':
        (snapshot['notification'] as Map?)?['when'] ?? raw['eventTime'],
    'transaction_key': payment?.transactionKey,
    'parse_outcome': parseOutcome,
    'metadata': metadata,
  };
}

/// Normal callback fields may contain an icon as Uint8List. Keep its identity,
/// size and omission reason, never megabytes of image pixels in diagnostic JSON.
Object? jsonSafeMetadata(Object? value) {
  if (value is Uint8List) {
    return {
      'type': 'bytes',
      'length': value.length,
      'sha256': sha256.convert(value).toString(),
      'omitted': 'binary_payload',
    };
  }
  if (value is Map) {
    return value.map(
      (key, item) => MapEntry(key.toString(), jsonSafeMetadata(item)),
    );
  }
  if (value is Iterable) return value.map(jsonSafeMetadata).toList();
  if (value == null || value is String || value is bool || value is int) {
    return value;
  }
  if (value is double && value.isFinite) return value;
  return value.toString();
}

class PhonePeDiagnosticOutbox {
  PhonePeDiagnosticOutbox({
    required this.store,
    required this.upload,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;
  final PaymentStore store;
  final Future<void> Function(Map<String, dynamic>) upload;
  final DateTime Function() clock;

  Future<void> drain(String owner) async {
    for (var i = 0; i < 50; i++) {
      if (await store.ownerId != owner) return;
      final job = await store.claimDiagnostic(owner, clock());
      if (job == null) return;
      try {
        if (await store.ownerId != owner) {
          throw StateError('Diagnostic owner changed');
        }
        final payload =
            jsonDecode(job['payload_json'] as String) as Map<String, dynamic>;
        await upload({...payload, 'owner_id': owner});
        await store.acknowledgeDiagnostic(job['id'] as String, owner);
      } catch (_) {
        await store.retryDiagnostic(job, clock());
        return;
      }
    }
  }
}
