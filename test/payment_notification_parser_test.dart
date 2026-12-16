import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';
import 'package:payment_tracker/payment_notification.dart';

NotificationEvent _event({
  required String packageName,
  required String title,
  required String text,
  String uniqueId = 'id-1',
}) {
  return NotificationEvent(
    uniqueId: uniqueId,
    packageName: packageName,
    title: title,
    text: text,
    createAt: DateTime.parse('2026-07-17T10:30:00Z'),
  );
}

void main() {
  test('parses PhonePe payment notification', () {
    final parsed = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.phonepe.app',
        title: 'Payment received',
        text: '₹250 received from Raju via UPI\nUPI Ref No: 12345\nraju@upi',
      ),
    );

    expect(parsed, isNotNull);
    expect(parsed!.appName, 'PhonePe');
    expect(parsed.amount, 250);
    expect(parsed.direction, PaymentDirection.incoming);
    expect(parsed.status, PaymentStatus.success);
    expect(parsed.counterparty, 'Raju');
    expect(parsed.upiId, 'raju@upi');
    expect(parsed.transactionId, '12345');
    expect(parsed.transactionKey, isNotEmpty);
  });

  test('parses PhonePe sent to you notification as incoming', () {
    final parsed = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.phonepe.app',
        title: '******1986: ******1986',
        text: 'sent ₹472 to you.',
      ),
    );

    expect(parsed, isNotNull);
    expect(parsed!.appName, 'PhonePe');
    expect(parsed.amount, 472);
    expect(parsed.direction, PaymentDirection.incoming);
    expect(parsed.status, PaymentStatus.success);
    expect(parsed.transactionKey, isNotEmpty);
  });

  test('parses Paytm Business incoming payment notification', () {
    final parsed = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.paytm.business',
        title: 'Payment successful',
        text:
            '₹1,200 received from ABC Stores\nTxn ID: TXN12345\nNote: Tea order',
      ),
    );

    expect(parsed, isNotNull);
    expect(parsed!.appName, 'Paytm Business');
    expect(parsed.amount, 1200);
    expect(parsed.direction, PaymentDirection.incoming);
    expect(parsed.status, PaymentStatus.success);
    expect(parsed.counterparty, 'ABC Stores');
    expect(parsed.transactionId, 'TXN12345');
    expect(parsed.note, contains('Tea order'));
    expect(parsed.transactionKey, isNotEmpty);
  });

  test('parses Google Pay notification', () {
    final parsed = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.google.android.apps.nbu.paisa.user',
        title: 'Money received',
        text: 'Rs. 80 received from Aman\nUPI Ref No: 998877',
      ),
    );

    expect(parsed, isNotNull);
    expect(parsed!.appName, 'Google Pay');
    expect(parsed.amount, 80);
    expect(parsed.direction, PaymentDirection.incoming);
    expect(parsed.status, PaymentStatus.success);
    expect(parsed.counterparty, contains('Aman'));
    expect(parsed.transactionId, '998877');
    expect(parsed.transactionKey, isNotEmpty);
  });

  test('parses Google Pay Business paid you notification', () {
    final parsed = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.google.android.apps.nbu.paisa.merchant',
        title: 'ARUNKUMARRAI paid you ₹472.00',
        text: 'NO REMARKS',
      ),
    );

    expect(parsed, isNotNull);
    expect(parsed!.appName, 'Google Pay Business');
    expect(parsed.amount, 472);
    expect(parsed.direction, PaymentDirection.incoming);
    expect(parsed.status, PaymentStatus.success);
    expect(parsed.counterparty, contains('ARUNKUMARRAI'));
    expect(parsed.transactionKey, isNotEmpty);
  });

  test('ignores non-payment notifications from supported apps', () {
    final parsed = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'net.one97.paytm',
        title: 'Promotional offer',
        text: 'Get cashback on your next recharge',
      ),
    );

    expect(parsed, isNull);
  });
  group('payment accuracy regressions', () {
    for (final text in [
      'You sent ₹500 to Raju',
      'You paid ₹500 to Raju',
      'Get ₹50 cashback credited on your next payment',
      '₹100 received from Raju',
    ]) {
      test('handles Google Pay: $text', () {
        final result = PaymentNotificationParser.tryParse(
          _event(
            packageName: 'com.google.android.apps.nbu.paisa.user',
            title: 'Payment successful',
            text: text,
          ),
        );
        expect(result != null, text == '₹100 received from Raju');
      });
    }
    for (final text in [
      'Payment received from Raju',
      '₹0 received from Raju',
      '₹1,2 received from Raju',
      '₹1.234 received from Raju',
      '₹100 received from Raju and ₹200 received from Aman',
    ]) {
      test('rejects missing, invalid, or ambiguous amount: $text', () {
        expect(
          PaymentNotificationParser.tryParse(
            _event(
              packageName: 'com.phonepe.app',
              title: 'Payment received',
              text: text,
            ),
          ),
          isNull,
        );
      });
    }
    test('extracts receipt amount instead of available balance', () {
      final result = PaymentNotificationParser.tryParse(
        _event(
          packageName: 'com.phonepe.app',
          title: 'Payment received',
          text: 'Available balance ₹1000. ₹250 received from Raju',
        ),
      );
      expect(result!.amount, 250);
    });
    test('supports Indian comma grouping', () {
      final result = PaymentNotificationParser.tryParse(
        _event(
          packageName: 'com.phonepe.app',
          title: 'Payment received',
          text: '₹1,25,000.50 received from Raju',
        ),
      );
      expect(result!.amount, 125000.50);
    });
    test('uses original post time, ignoring processing time', () {
      final time = DateTime.utc(2026, 12, 9, 23, 59);
      final result = PaymentNotificationParser.tryParse(
        NotificationEvent.fromMap({
          '_id': 'one',
          'package_name': 'com.phonepe.app',
          'title': 'Payment received',
          'text': '₹100 received from Raju',
          'timestamp': time.millisecondsSinceEpoch,
        }),
      );
      expect(result!.receivedAt, time);
    });
    test('rejects group summary notifications', () {
      expect(
        PaymentNotificationParser.tryParse(
          NotificationEvent(
            packageName: 'com.phonepe.app',
            title: 'Payment received',
            text: '₹100 received from Raju',
            isGroup: true,
          ),
        ),
        isNull,
      );
    });
  });

  group('transaction identities', () {
    PaymentNotification parse(String source, DateTime time, String text) =>
        PaymentNotificationParser.tryParse(
          NotificationEvent(
            packageName: 'com.phonepe.app',
            title: 'Payment received',
            text: text,
            uniqueId: source,
            createAt: time,
          ),
        )!;
    final morning = DateTime.utc(2026, 12, 10, 10);
    test('preserves separate same-value receipts', () {
      final first = parse('one', morning, '₹100 received from Raju');
      final second = parse(
        'two',
        morning.add(const Duration(hours: 1)),
        '₹100 received from Raju',
      );
      expect(first.transactionKey, isNot(second.transactionKey));
    });
    test('allows Android to reuse a notification ID', () {
      expect(
        parse('one', morning, '₹100 received from Raju').transactionKey,
        isNot(
          parse(
            'one',
            morning.add(const Duration(hours: 1)),
            '₹100 received from Raju',
          ).transactionKey,
        ),
      );
    });
    test('replayed occurrence retains its identity', () {
      expect(
        parse('one', morning, '₹100 received from Raju').transactionKey,
        parse('one', morning, '₹100 received from Raju').transactionKey,
      );
    });
    test(
      'same reference survives wording, date, source and status changes',
      () {
        final first = parse(
          'one',
          morning,
          '₹100 received from Raju. UTR: 123456789012. Processing',
        );
        final second = parse(
          'two',
          morning.add(const Duration(days: 1)),
          '₹100 received from Raju via UPI. UTR: 123456789012',
        );
        expect(first.status, PaymentStatus.pending);
        expect(second.status, PaymentStatus.success);
        expect(first.transactionKey, second.transactionKey);
        expect(first.transactionKey, matches(RegExp(r'^v2:[a-f0-9]{64}$')));
      },
    );
    test('different references remain separate', () {
      expect(
        parse(
          'one',
          morning,
          '₹100 received from Raju. UTR: 123456789012',
        ).transactionKey,
        isNot(
          parse(
            'one',
            morning,
            '₹100 received from Raju. UTR: 123456789013',
          ).transactionKey,
        ),
      );
    });
  });
  test('currency amount may end with sentence punctuation', () {
    final result = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.phonepe.app',
        title: 'Payment received',
        text: 'Raju paid you ₹100.',
      ),
    );
    expect(result!.amount, 100);
  });
  group('receipt intent', () {
    for (final text in [
      'Payment request received for ₹500',
      '₹500 not received',
      '₹500 will be received',
      'Refund of ₹500 will be processed',
    ]) {
      test('rejects an unconfirmed receipt: $text', () {
        expect(
          PaymentNotificationParser.tryParse(
            _event(
              packageName: 'com.phonepe.app',
              title: 'Payment update',
              text: text,
            ),
          ),
          isNull,
        );
      });
    }
    test('keeps an actual cashback receipt', () {
      expect(
        PaymentNotificationParser.tryParse(
          _event(
            packageName: 'com.phonepe.app',
            title: 'Cashback received',
            text: '₹50 received as cashback',
          ),
        )!.amount,
        50,
      );
    });
  });
  test('unavailable reference text cannot merge separate receipts', () {
    final first = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.phonepe.app',
        title: 'Payment received',
        text: '₹100 received from Raju. UTR: unavailable',
        uniqueId: 'one',
      ),
    )!;
    final second = PaymentNotificationParser.tryParse(
      _event(
        packageName: 'com.phonepe.app',
        title: 'Payment received',
        text: '₹100 received from Raju. UTR: unavailable',
        uniqueId: 'two',
      ),
    )!;
    expect(first.transactionId, isNull);
    expect(first.transactionKey, isNot(second.transactionKey));
  });
}
