import 'dart:async';
import 'dart:isolate';
import 'dart:developer' as developer;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';

import 'payment_backend.dart';
import 'payment_notification.dart';
import 'supabase_settings.dart';

enum ListenerState { unsupported, permissionRequired, listening, inactive }

class PaymentSync {
  static const String _uiPortName = 'payment_tracker_payment_port';
  static const Duration _dedupeWindow = Duration(seconds: 5);
  static final StreamController<PaymentNotification> _controller =
      StreamController<PaymentNotification>.broadcast();
  static final Map<String, DateTime> _recentSignatures = <String, DateTime>{};
  static ReceivePort? _uiPort;
  static bool _uiBridgeReady = false;

  static Stream<PaymentNotification> get payments => _controller.stream;

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static void ensureUiBridge() {
    if (_uiBridgeReady) {
      return;
    }

    _uiPort = ReceivePort();
    IsolateNameServer.removePortNameMapping(_uiPortName);
    IsolateNameServer.registerPortWithName(_uiPort!.sendPort, _uiPortName);
    _uiPort!.listen(_onMessage);
    _uiBridgeReady = true;
  }

  static Future<ListenerState> startListening() async {
    ensureUiBridge();

    if (!_isAndroid) {
      return ListenerState.unsupported;
    }

    final hasPermission = await NotificationsListener.hasPermission ?? false;
    if (!hasPermission) {
      return ListenerState.permissionRequired;
    }

    await NotificationsListener.initialize(
      callbackHandle: paymentSyncBackgroundNotificationCallback,
    );

    final started = await _ensureRunning();
    if (!started) {
      return ListenerState.inactive;
    }

    return ListenerState.listening;
  }

  static Future<bool> ensureRunning() async {
    if (!_isAndroid) {
      return false;
    }

    final hasPermission = await NotificationsListener.hasPermission ?? false;
    if (!hasPermission) {
      return false;
    }

    await NotificationsListener.initialize(
      callbackHandle: paymentSyncBackgroundNotificationCallback,
    );

    return _ensureRunning();
  }

  static Future<bool> isRunning() async {
    if (!_isAndroid) {
      return false;
    }
    return await NotificationsListener.isRunning ?? false;
  }

  static Future<void> openPermissionSettings() async {
    if (!_isAndroid) {
      return;
    }
    await NotificationsListener.openPermissionSettings();
  }

  static Future<bool> _ensureRunning() async {
    final isRunning = await NotificationsListener.isRunning ?? false;
    if (isRunning) {
      _log('Notification listener service already running');
      return true;
    }

    _log('Notification listener service is not running, starting it now');
    final started = await NotificationsListener.startService(
      foreground: true,
      title: 'Payment tracker',
      description: 'Listening for payment notifications',
    );
    _log('Notification listener service start result: $started');
    return started == true;
  }

  static void _onMessage(dynamic message) {
    if (message is PaymentNotification) {
      _emit(message);
      return;
    }

    if (message is Map) {
      _emit(PaymentNotification.fromMap(message));
    }
  }

  static void _emit(PaymentNotification notification) {
    final signature =
        '${notification.transactionKey}:${notification.status.name}';
    final now = DateTime.now();
    _recentSignatures.removeWhere(
      (_, seenAt) => now.difference(seenAt) > _dedupeWindow,
    );
    if (_recentSignatures.containsKey(signature)) {
      return;
    }
    _recentSignatures[signature] = now;
    _controller.add(notification);
  }

  static Future<void> stopListening() async {
    if (_isAndroid) {
      await NotificationsListener.stopService();
    }
  }

  static void _log(String message) {
    developer.log(message, name: 'PaymentTracker');
  }
}

@pragma('vm:entry-point')
void paymentSyncBackgroundNotificationCallback(NotificationEvent event) {
  unawaited(_captureNotification(event));
}

Future<void> _captureNotification(NotificationEvent event) async {
  if (!isSupabaseConfigured) {
    return;
  }
  final savedKeys = <String>[];
  try {
    // Starting a headless engine also resumes durable retries. Diagnostics for
    // supported payment apps retain parser rejections independently of payments.
    if (!PaymentNotificationParser.supportsPackage(event.packageName)) {
      await PaymentBackendClient.instance.initialize();
      return;
    }
    for (final parsed in PaymentNotificationParser.parseAll(event)) {
      if (!await PaymentBackendClient.instance.savePayment(
        parsed,
        background: true,
      )) {
        continue;
      }
      savedKeys.add(parsed.transactionKey);
      IsolateNameServer.lookupPortByName(
        PaymentSync._uiPortName,
      )?.send(parsed.toMap());
    }
  } catch (_) {
    developer.log(
      'Payment capture could not complete; check local storage and configuration',
      name: 'PaymentTracker',
    );
  } finally {
    await PaymentBackendClient.instance.capturePaymentDiagnostic(
      event,
      savedKeys: savedKeys,
    );
  }
}
