import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';

void capture(NotificationEvent event) {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'native queue is released only after this engine registers its callback',
    () async {
      final calls = <String>[];
      const plugin = MethodChannel('flutter_notification_listener/method');
      const background = MethodChannel(
        'flutter_notification_listener/bg_method',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(plugin, (call) async {
        calls.add(call.method);
        return true;
      });
      messenger.setMockMethodCallHandler(background, (call) async {
        calls.add(call.method);
        expect(calls, [
          'plugin.initialize',
          'plugin.registerEventHandle',
          'service.initialized',
        ]);
        return true;
      });
      try {
        await NotificationsListener.initialize(callbackHandle: capture);
        expect(calls.last, 'service.initialized');
      } finally {
        messenger.setMockMethodCallHandler(plugin, null);
        messenger.setMockMethodCallHandler(background, null);
      }
    },
  );
  test('initialization can precede native service binding', () async {
    final calls = <String>[];
    const plugin = MethodChannel('flutter_notification_listener/method');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(plugin, (call) async {
      calls.add(call.method);
      return true;
    });
    try {
      // No native background-channel receiver exists until the service binds.
      await NotificationsListener.initialize(callbackHandle: capture);
      expect(calls, ['plugin.initialize', 'plugin.registerEventHandle']);
    } finally {
      messenger.setMockMethodCallHandler(plugin, null);
    }
  });
}
