import 'package:flutter_notification_listener/flutter_notification_listener.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:payment_tracker/payment_notification.dart';
import 'package:payment_tracker/phonepe_diagnostics.dart';

NotificationEvent merchant(String title, String body, {bool summary = false}) =>
    NotificationEvent(
      packageName: 'com.google.android.apps.nbu.paisa.merchant',
      title: title,
      text: body,
      uniqueId: 'merchant-receipt',
      timestamp: 1797342232490,
      isGroup: summary,
    );
const settlement = 'The amount will be sent to your bank account.';

Map<String, Object> message(
  int time, {
  String text = 'sent ₹310 to you.',
  String sender = 'Sample Sender',
}) => {'time': time, 'sender': sender, 'text': text};
NotificationEvent phone(
  List<Object?> messages, {
  int post = 1797342232490,
  int when = 1797342232472,
  String text = 'sent ₹310 to you.',
  bool legacy = false,
  String source = 'same-notification',
  bool summary = false,
}) => NotificationEvent.fromMap({
  '_id': source,
  'key': 'same-key',
  'package_name': 'com.phonepe.app',
  'title': 'Sample Sender: Sample Sender',
  'text': text,
  'timestamp': post,
  'isGroup': summary,
  if (!legacy) 'receiptMessages': messages,
  'phonepeMetadata': {
    'captureId': 'callback-$post',
    'notification': {
      'when': when,
      'extras': {'android.messages': messages},
    },
  },
});

void main() {
  group('Google Pay Business receipts', () {
    for (final title in [
      '₹310.00 received from Sample Sender at 6:50 PM',
      '₹400.00 received from Sample Sender at 11:05 AM',
      'Sample Sender paid you ₹585.00',
    ]) {
      test('accepts confirmed receipt with future settlement: $title', () {
        final parsed = PaymentNotificationParser.tryParse(
          merchant(title, settlement),
        );
        expect(parsed, isNotNull);
        expect(parsed!.status, PaymentStatus.success);
        expect(parsed.rawBody, settlement);
        expect(parsed.counterparty, contains('Sample Sender'));
      });
    }
    for (final fixture in [
      [
        '₹1,360.00 deposited',
        '₹1,360.00 for transactions settled to your bank account',
      ],
      ['You sent ₹310 to Sample Sender', settlement],
      ['Payment request', 'Sample Sender requested ₹310'],
      [
        '₹310.00 received from Sample Sender',
        'You paid ₹310 to Another Person. $settlement',
      ],
      [
        '₹310.00 received from Sample Sender',
        '₹400 received from Another Person. $settlement',
      ],
      ['₹310.00 will be received from Sample Sender', settlement],
      [
        '₹310.00 received from Sample Sender',
        'Payment failed. You were debited ₹310.',
      ],
    ]) {
      test('rejects non-receipts or conflicting content: ${fixture.first}', () {
        expect(
          PaymentNotificationParser.tryParse(merchant(fixture[0], fixture[1])),
          isNull,
        );
      });
    }
    test('rejects summary despite receipt title', () {
      expect(
        PaymentNotificationParser.parseAll(
          merchant('₹310 received from Sender', settlement, summary: true),
        ),
        isEmpty,
      );
    });
  });
  group('PhonePe message identity', () {
    test('same message survives changed post time and Notification.when', () {
      final a = PaymentNotificationParser.tryParse(
        phone([message(1797342219470)]),
      )!;
      final b = PaymentNotificationParser.tryParse(
        phone(
          [message(1797342219470)],
          post: 1797342232492,
          when: 1797342232450,
        ),
      )!;
      expect(a.transactionKey, b.transactionKey);
      expect(a.receivedAt, isNot(b.receivedAt));
    });
    test('same-value messages with distinct times remain separate', () {
      final payments = PaymentNotificationParser.parseAll(
        phone([message(1797342219470), message(1797342219471)]),
      );
      expect(payments.length, 2);
      expect(payments.map((p) => p.transactionKey).toSet().length, 2);
    });
    test(
      'each receipt in a multi-message notification is parsed, replay remains stable',
      () {
        final messages = [
          message(1797342219470),
          message(1797342219471, text: 'sent ₹400 to you.'),
        ];
        final first = PaymentNotificationParser.parseAll(
          phone(messages, text: 'sent ₹400 to you.'),
        );
        final second = PaymentNotificationParser.parseAll(
          phone(messages.reversed.toList(), post: 1797342232492),
        );
        expect(first.map((p) => p.amount).toSet(), {310, 400});
        expect(
          first.map((p) => p.transactionKey).toSet(),
          second.map((p) => p.transactionKey).toSet(),
        );
      },
    );
    test('tryParse matches message text instead of array position', () {
      final m = message(1797342219470);
      final one = PaymentNotificationParser.tryParse(phone([m]))!;
      final several = PaymentNotificationParser.tryParse(
        phone([message(1797342219471, text: 'sent ₹400 to you.'), m]),
      )!;
      expect(one.transactionKey, several.transactionKey);
    });
    test('old diagnostic snapshots produce the same stable identity', () {
      final m = [message(1797342219470)];
      expect(
        PaymentNotificationParser.tryParse(phone(m))!.transactionKey,
        PaymentNotificationParser.tryParse(
          phone(m, legacy: true),
        )!.transactionKey,
      );
    });
    test('missing or invalid metadata retains occurrence fallback', () {
      for (final m in <List<Object?>>[
        [],
        [
          {'time': 0, 'sender': 'Sender', 'text': 'sent ₹310 to you.'},
        ],
        ['malformed'],
      ]) {
        expect(
          PaymentNotificationParser.tryParse(phone(m))!.transactionKey,
          isNot(
            PaymentNotificationParser.tryParse(
              phone(m, post: 1797342232492),
            )!.transactionKey,
          ),
        );
      }
    });
    test('references still identify across message changes', () {
      final a = PaymentNotificationParser.parseAll(
        phone([
          message(
            1797342219470,
            text: '₹310 received from Sender. UTR: 123456789012',
          ),
        ]),
      ).single;
      final b = PaymentNotificationParser.parseAll(
        phone([
          message(
            1797342219471,
            text: '₹310 received from Sender. UTR: 123456789012. Processing',
          ),
        ], source: 'different'),
      ).single;
      expect(a.transactionKey, b.transactionKey);
      expect(b.status, PaymentStatus.pending);
    });
    test(
      'replayed message list does not duplicate and summaries stay excluded',
      () {
        final m = message(1797342219470);
        expect(PaymentNotificationParser.parseAll(phone([m, m])).length, 1);
        expect(
          PaymentNotificationParser.parseAll(phone([m], summary: true)),
          isEmpty,
        );
      },
    );
  });
  test(
    'Google Pay rejections keep content and reasons without unrelated apps',
    () {
      final rejected = paymentDiagnostic(
        merchant(
          '₹1360 deposited',
          'Transactions settled to your bank account',
        ),
      )!;
      expect(rejected['parse_outcome'], 'rejected');
      expect(rejected['metadata']['callback']['title'], '₹1360 deposited');
      expect(rejected['metadata']['parser']['reasons'], isNotEmpty);
      expect(
        paymentDiagnostic(NotificationEvent(packageName: 'com.whatsapp')),
        isNull,
      );
      final accepted = paymentDiagnostic(
        merchant('₹310 received from Sample Sender', settlement),
        savedKeys: ['saved-key'],
      )!;
      expect(accepted['parse_outcome'], 'accepted');
      expect(accepted['metadata']['parser']['savedLocally'], ['saved-key']);
    },
  );
}
