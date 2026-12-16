import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_notification_listener/flutter_notification_listener.dart';

typedef PaymentParseLogger = void Function(String message);

enum PaymentDirection { incoming, outgoing, unknown }

enum PaymentStatus { success, failed, pending, reversed, unknown }

extension PaymentStatusPriority on PaymentStatus {
  int get priority => switch (this) {
    PaymentStatus.unknown => 0,
    PaymentStatus.pending => 1,
    PaymentStatus.failed => 2,
    PaymentStatus.success => 3,
    PaymentStatus.reversed => 4,
  };
}

class PaymentNotification {
  final String transactionKey;
  final String sourceId;
  final String packageName;
  final String appName;
  final DateTime receivedAt;
  final String rawTitle;
  final String rawBody;
  final String rawText;
  final PaymentDirection direction;
  final PaymentStatus status;
  final double? amount;
  final String? currency;
  final String? counterparty;
  final String? upiId;
  final String? transactionId;
  final String? referenceId;
  final String? note;
  final String? maskedAccount;

  const PaymentNotification({
    required this.transactionKey,
    required this.sourceId,
    required this.packageName,
    required this.appName,
    required this.receivedAt,
    required this.rawTitle,
    required this.rawBody,
    required this.rawText,
    required this.direction,
    required this.status,
    this.amount,
    this.currency,
    this.counterparty,
    this.upiId,
    this.transactionId,
    this.referenceId,
    this.note,
    this.maskedAccount,
  });

  factory PaymentNotification.fromMap(Map<dynamic, dynamic> map) {
    return PaymentNotification(
      transactionKey: map['transactionKey']?.toString() ?? '',
      sourceId: map['sourceId']?.toString() ?? '',
      packageName: map['packageName']?.toString() ?? '',
      appName: map['appName']?.toString() ?? '',
      receivedAt:
          DateTime.tryParse(map['receivedAt']?.toString() ?? '') ??
          DateTime.now(),
      rawTitle: map['rawTitle']?.toString() ?? '',
      rawBody: map['rawBody']?.toString() ?? '',
      rawText: map['rawText']?.toString() ?? '',
      direction: PaymentDirection.values.firstWhere(
        (value) => value.name == map['direction'],
        orElse: () => PaymentDirection.unknown,
      ),
      status: PaymentStatus.values.firstWhere(
        (value) => value.name == map['status'],
        orElse: () => PaymentStatus.unknown,
      ),
      amount: (map['amount'] as num?)?.toDouble(),
      currency: map['currency']?.toString(),
      counterparty: map['counterparty']?.toString(),
      upiId: map['upiId']?.toString(),
      transactionId: map['transactionId']?.toString(),
      referenceId: map['referenceId']?.toString(),
      note: map['note']?.toString(),
      maskedAccount: map['maskedAccount']?.toString(),
    );
  }

  factory PaymentNotification.fromBackend(Map<String, dynamic> row) {
    final id = row['id']?.toString() ?? '';
    final timestamp = DateTime.tryParse(row['timestamp']?.toString() ?? '');
    if (id.isEmpty || timestamp == null) {
      throw const FormatException('Invalid payment history record');
    }
    final key = row['transaction_key']?.toString() ?? '';
    return PaymentNotification.fromMap({
      // Legacy payments without a transaction key must remain separate records.
      'transactionKey': key.isEmpty ? 'remote:$id' : key,
      'sourceId': row['source_id'],
      'packageName': row['package_name'],
      'appName': row['app_name'],
      'receivedAt': timestamp.toUtc().toIso8601String(),
      'rawTitle': row['raw_title'],
      'rawBody': row['raw_body'] ?? row['raw_text'],
      'rawText': row['raw_text'],
      'direction': row['received'] == true ? 'incoming' : 'outgoing',
      'status': row['status'],
      'amount': num.tryParse(row['amount']?.toString() ?? ''),
      'currency': row['currency'],
      'counterparty': row['payee_name'],
      'upiId': row['upi_id'],
      'transactionId': row['transaction_id'],
      'referenceId': row['reference_id'],
      'note': row['note'],
      'maskedAccount': row['masked_account'],
    });
  }

  Map<String, dynamic> toMap() {
    return <String, dynamic>{
      'transactionKey': transactionKey,
      'sourceId': sourceId,
      'packageName': packageName,
      'appName': appName,
      'receivedAt': receivedAt.toIso8601String(),
      'rawTitle': rawTitle,
      'rawBody': rawBody,
      'rawText': rawText,
      'direction': direction.name,
      'status': status.name,
      'amount': amount,
      'currency': currency,
      'counterparty': counterparty,
      'upiId': upiId,
      'transactionId': transactionId,
      'referenceId': referenceId,
      'note': note,
      'maskedAccount': maskedAccount,
    };
  }

  Map<String, dynamic> toBackendPayload() {
    return <String, dynamic>{
      'transaction_key': transactionKey,
      'source_id': sourceId,
      'package_name': packageName,
      'app_name': appName,
      'amount': amount,
      'received': direction == PaymentDirection.incoming,
      'payee_name': counterparty,
      'timestamp': receivedAt.toUtc().toIso8601String(),
      'status': status.name,
      'transaction_id': transactionId,
      'reference_id': referenceId,
      'upi_id': upiId,
      'currency': currency,
      'raw_title': rawTitle,
      'raw_body': rawBody,
      'raw_text': rawText,
      'note': note,
      'masked_account': maskedAccount,
    };
  }

  String get formattedAmount {
    final value = amount;
    if (value == null) {
      return 'Amount unavailable';
    }

    final decimals = value % 1 == 0 ? 0 : 2;
    final number = _withCommas(value.toStringAsFixed(decimals));
    final prefix = currency == null || currency!.isEmpty ? '₹' : '$currency ';
    return '$prefix$number';
  }

  String get statusLabel {
    switch (status) {
      case PaymentStatus.success:
        return 'Success';
      case PaymentStatus.failed:
        return 'Failed';
      case PaymentStatus.pending:
        return 'Pending';
      case PaymentStatus.reversed:
        return 'Reversed';
      case PaymentStatus.unknown:
        return 'Unknown';
    }
  }

  String get directionLabel {
    switch (direction) {
      case PaymentDirection.incoming:
        return 'Incoming';
      case PaymentDirection.outgoing:
        return 'Outgoing';
      case PaymentDirection.unknown:
        return 'Unknown';
    }
  }

  static String _withCommas(String value) {
    final parts = value.split('.');
    final buffer = StringBuffer();
    final digits = parts.first;
    var count = 0;
    for (var i = digits.length - 1; i >= 0; i--) {
      buffer.write(digits[i]);
      count++;
      if (i > 0 && count % 3 == 0) {
        buffer.write(',');
      }
    }
    final formattedInt = buffer.toString().split('').reversed.join();
    if (parts.length == 1) {
      return formattedInt;
    }
    return '$formattedInt.${parts[1]}';
  }
}

class PaymentNotificationParser {
  static const Map<String, String> _packageLabels = {
    'com.phonepe.app': 'PhonePe',
    'com.google.android.apps.nbu.paisa.user': 'Google Pay',
    'com.google.android.apps.nbu.paisa.merchant': 'Google Pay Business',
    'com.paytm.business': 'Paytm Business',
    'net.one97.paytm': 'Paytm',
  };

  static final RegExp _amountPrefix = RegExp(
    r'(?:₹|\brs\.?|\binr)\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)(?![0-9,]|\.[0-9])',
    caseSensitive: false,
  );
  static final RegExp _amountSuffix = RegExp(
    r'\b([0-9][0-9,]*(?:\.[0-9]{1,2})?)\s*(?:₹|rs\.?\b|inr\b)',
    caseSensitive: false,
  );
  static final RegExp _upiId = RegExp(
    r'\b[a-z0-9._-]+@[a-z0-9._-]+\b',
    caseSensitive: false,
  );
  static final RegExp _transactionId = RegExp(
    r'\b(?:utr|rrn|upi ref(?:erence)?(?: no)?|txn(?: id| ref(?:erence)?(?: no)?| no)?|transaction id|reference no|ref no|order id|approval code)\s*[:#\-]?\s*([a-z0-9/-]+)\b',
    caseSensitive: false,
  );
  static final RegExp _maskedAccount = RegExp(
    r'\b(?:a\/c|account|acct)(?:\s+ending)?(?:\s+(?:no\.?|number))?\s*[:\-]?\s*([x*0-9]{3,})\b',
    caseSensitive: false,
  );
  static final RegExp _note = RegExp(
    r'\b(?:note|remarks?|message|towards|for)\s*[:\-]\s*([^\n|]{2,120})',
    caseSensitive: false,
  );

  /// MessagingStyle may include several receipts in one notification update.
  static List<PaymentNotification> parseAll(
    NotificationEvent event, {
    PaymentParseLogger? logger,
  }) {
    final messages = _phonePeMessages(event);
    if (event.isGroup == true || messages.isEmpty) {
      final payment = tryParse(event, logger: logger);
      return payment == null ? [] : [payment];
    }
    final payments = <String, PaymentNotification>{};
    for (final message in messages) {
      final payment = tryParse(
        NotificationEvent.fromMap({
          '_id': event.uniqueId,
          'key': event.key,
          'package_name': event.packageName,
          'timestamp': event.timestamp,
          'title': message['sender'],
          'text': message['text'],
          'receiptMessages': [message],
        }),
        logger: logger,
      );
      if (payment != null) payments[payment.transactionKey] = payment;
    }
    return payments.values.toList();
  }

  static List<Map<String, Object>> _phonePeMessages(NotificationEvent event) {
    if (event.packageName != 'com.phonepe.app') return [];
    final raw = event.raw;
    Object? values = raw?['receiptMessages'];
    // Compatibility with snapshots captured by 1.0.4, including reconciliation.
    if (values == null) {
      final native = raw?['phonepeMetadata'];
      final notification = native is Map ? native['notification'] : null;
      final extras = notification is Map ? notification['extras'] : null;
      values = extras is Map ? extras['android.messages'] : null;
    }
    if (values is! List) return [];
    final result = <Map<String, Object>>[];
    for (final value in values) {
      if (value is! Map) continue;
      final time = value['time'];
      final text = value['text'];
      final person = value['sender_person'];
      final sender = value['sender'] ?? (person is Map ? person['name'] : null);
      if (time is! int ||
          time <= 0 ||
          time > 8640000000000000 ||
          text is! String ||
          sender is! String) {
        continue;
      }
      if (_normalize(text).isEmpty || _normalize(sender).isEmpty) continue;
      result.add({
        'time': time,
        'sender': _normalize(sender),
        'text': _normalize(text),
      });
    }
    return result;
  }

  static PaymentNotification? tryParse(
    NotificationEvent event, {
    PaymentParseLogger? logger,
  }) {
    final packageName = event.packageName?.trim() ?? '';
    if (!_packageLabels.containsKey(packageName)) {
      logger?.call(
        'Rejected notification from unsupported package: $packageName',
      );
      return null;
    }

    final candidate = _buildCandidateText(event);
    if (candidate.isEmpty) {
      logger?.call(
        'Rejected notification from $packageName because candidate text was empty',
      );
      return null;
    }

    if (event.isGroup == true || _isSolicitation(candidate)) {
      logger?.call('Rejected summary, promotion, or payment request');
      return null;
    }
    // GPay Business confirms receipt in the title, then explains the later
    // bank settlement in its body. Only this exact sentence is neutral context.
    final directionText =
        packageName == 'com.google.android.apps.nbu.paisa.merchant' &&
            _isMerchantReceiptTitle(_normalize(event.title)) &&
            _normalize(event.text).toLowerCase() ==
                'the amount will be sent to your bank account.'
        ? candidate.replaceAll(
            RegExp(
              r'The amount will be sent to your bank account\.',
              caseSensitive: false,
            ),
            '',
          )
        : candidate;
    final direction = _extractDirection(
      directionText,
      packageName: packageName,
    );
    if (direction != PaymentDirection.incoming) {
      logger?.call('Rejected notification without an incoming payment signal');
      return null;
    }
    final amount = _extractAmount(candidate);
    if (amount == null || amount <= 0 || amount > 9999999999.99) {
      logger?.call('Rejected notification with missing or ambiguous amount');
      return null;
    }
    final status = _extractStatus(candidate);
    final upiId = _firstMatch(candidate, [_upiId]);
    final reference = _firstGroup(candidate, [_transactionId]);
    // Placeholder text such as "reference not available" is not an identity.
    final transactionId =
        reference != null &&
            RegExp(
              r'^(?=[a-z0-9/-]*[0-9])[a-z0-9/-]{5,128}$',
              caseSensitive: false,
            ).hasMatch(reference)
        ? reference
        : null;
    final maskedAccount = _firstGroup(candidate, [_maskedAccount]);
    final note = _firstGroup(candidate, [_note]);
    final counterparty = _extractCounterparty(candidate, direction);
    final rawTitle = event.title?.trim() ?? '';
    final rawBody = event.text?.trim() ?? '';
    final receivedAt = event.timestamp != null && event.timestamp! > 0
        ? DateTime.fromMillisecondsSinceEpoch(event.timestamp!, isUtc: true)
        : (event.createAt ?? DateTime.now()).toUtc();
    final sourceId = event.uniqueId?.trim();
    final notificationId = sourceId != null && sourceId.isNotEmpty
        ? sourceId
        : '${packageName}_${receivedAt.microsecondsSinceEpoch}';
    final transactionKey = _buildTransactionKey(
      packageName: packageName,
      transactionId: transactionId,
      sourceId: notificationId,
      receivedAt: receivedAt,
      message: _matchingPhonePeMessage(event),
    );
    logger?.call('Parsed incoming payment (${status.name})');

    return PaymentNotification(
      transactionKey: transactionKey,
      sourceId: notificationId,
      packageName: packageName,
      appName: _packageLabels[packageName] ?? packageName,
      receivedAt: receivedAt,
      rawTitle: rawTitle,
      rawBody: rawBody,
      rawText: candidate,
      direction: direction,
      status: status,
      amount: amount,
      currency: _extractCurrency(candidate),
      counterparty: counterparty,
      upiId: upiId,
      transactionId: transactionId,
      referenceId: transactionId,
      note: note,
      maskedAccount: maskedAccount,
    );
  }

  // A reference identifies a transaction across notification text/status updates.
  // PhonePe chat messages have their own stable arrival time across reposts.
  // Without message metadata, keep occurrence identity: IDs alone are reusable.
  static String _buildTransactionKey({
    required String packageName,
    required String? transactionId,
    required String sourceId,
    required DateTime receivedAt,
    Map<String, Object>? message,
  }) {
    final reference = transactionId?.trim().toLowerCase();
    final identity = reference != null && reference.isNotEmpty
        ? ['reference', packageName, reference]
        : message != null
        ? [
            'phonepe-message',
            packageName,
            sourceId,
            message['time'],
            message['sender'],
            message['text'],
          ]
        : [
            'notification',
            packageName,
            sourceId,
            receivedAt.toUtc().microsecondsSinceEpoch,
          ];
    return 'v2:${sha256.convert(utf8.encode(jsonEncode(identity)))}';
  }

  static Map<String, Object>? _matchingPhonePeMessage(NotificationEvent event) {
    final matches = _phonePeMessages(
      event,
    ).where((message) => message['text'] == _normalize(event.text)).toList();
    // Ambiguous messages must be split by parseAll, never guessed from an index.
    return matches.length == 1 ? matches.single : null;
  }

  static bool _isMerchantReceiptTitle(String title) => RegExp(
    r'^(?:(?:₹|Rs\.?|INR)\s*[0-9][0-9,.]*\s+received from\s+.+|.+\s+paid you\s+(?:₹|Rs\.?|INR)\s*[0-9][0-9,.]*)$',
    caseSensitive: false,
  ).hasMatch(title);

  static bool supportsPackage(String? packageName) =>
      _packageLabels.containsKey(packageName?.trim());

  static bool _isSolicitation(String text) => RegExp(
    r'\b(?:offer|next payment|next recharge|up to|request|requested|requesting|reminder|payment due|pay now|will be credited|will receive|can receive)\b|\bget\b[^|]*\bcashback\b|\b(?:will be|to be|may be)\s+(?:received|credited|processed|added|refunded)\b|\b(?:not|never)\s+(?:been\s+)?(?:received|credited|paid)\b',
    caseSensitive: false,
  ).hasMatch(text);

  static String _buildCandidateText(NotificationEvent event) {
    final raw = event.raw ?? const <dynamic, dynamic>{};
    final parts = <String?>[
      event.title?.toString(),
      event.text?.toString(),
      event.message?.toString(),
      raw['bigText']?.toString(),
      raw['subText']?.toString(),
      raw['summaryText']?.toString(),
      raw['text']?.toString(),
      raw['tickerText']?.toString(),
    ];

    final buffer = StringBuffer();
    final seen = <String>{};
    for (final part in parts) {
      final normalized = _normalize(part);
      if (normalized.isEmpty || !seen.add(normalized)) {
        continue;
      }
      if (buffer.isNotEmpty) {
        buffer.write(' | ');
      }
      buffer.write(normalized);
    }
    return buffer.toString();
  }

  static double? _extractAmount(String text) {
    final amounts = <double>{};
    final contextual = <double>{};
    for (final pattern in [_amountPrefix, _amountSuffix]) {
      for (final match in pattern.allMatches(text)) {
        final digits = match.group(1)!;
        if (digits.contains(',') &&
            !RegExp(
              r'^(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,2}(?:,[0-9]{2})*,[0-9]{3})(?:\.[0-9]{1,2})?$',
            ).hasMatch(digits)) {
          continue;
        }
        final before = text.substring(0, match.start).toLowerCase();
        final after = text.substring(match.end).toLowerCase();
        if (RegExp(
          r'\bbalance(?:\s+(?:is|of))?\s*[:=\-]?\s*$',
        ).hasMatch(before)) {
          continue;
        }
        final value = double.tryParse(digits.replaceAll(',', ''));
        if (value == null || !value.isFinite) {
          continue;
        }
        amounts.add(value);
        if (RegExp(
              r'\b(?:received|credited|paid you|sent you|sent|refund|refund of)(?:\s+(?:a payment|payment|amount|of|successfully))*\s*$',
            ).hasMatch(before) ||
            RegExp(
              r'^\s*(?:(?:has been|was|is|successfully)\s+)*(?:received|credited|from|to you|to your)\b',
            ).hasMatch(after)) {
          contextual.add(value);
        }
      }
    }
    if (contextual.length == 1) {
      return contextual.single;
    }
    return contextual.isEmpty && amounts.length == 1 ? amounts.single : null;
  }

  static String _extractCurrency(String text) => 'INR';

  static PaymentDirection _extractDirection(
    String text, {
    required String packageName,
  }) {
    // Explicit outgoing language wins over generic words in the title.
    if (RegExp(
      r'\b(?:you (?:have )?(?:paid|sent|transferred)|paid to|sent to|debited|deducted|spent|withdrawn)\b',
      caseSensitive: false,
    ).hasMatch(text)) {
      return PaymentDirection.outgoing;
    }
    if (RegExp(
          r'\b(?:received|credited|paid you|sent you|refund(?:ed)?|added)\b',
          caseSensitive: false,
        ).hasMatch(text) ||
        RegExp(
          r'\bsent\s+(?:₹|rs\.?|inr)\s*[0-9][0-9,.]*\s+to (?:you|your bank account)\b',
          caseSensitive: false,
        ).hasMatch(text)) {
      return PaymentDirection.incoming;
    }
    if (packageName.startsWith('com.google.android.apps.nbu.paisa.') &&
        RegExp(
          r'\b[a-z][a-z ._-]+\s+(?:has )?sent\s+(?:₹|rs\.?|inr)\s*[0-9]',
          caseSensitive: false,
        ).hasMatch(text)) {
      return PaymentDirection.incoming;
    }
    return PaymentDirection.unknown;
  }

  static PaymentStatus _extractStatus(String text) {
    final lower = text.toLowerCase();
    if (_containsAny(lower, [
      'failed',
      'declined',
      'rejected',
      'unsuccessful',
      'not completed',
    ])) {
      return PaymentStatus.failed;
    }
    if (_containsAny(lower, [
      'pending',
      'processing',
      'initiated',
      'in progress',
    ])) {
      return PaymentStatus.pending;
    }
    if (_containsAny(lower, ['reversed', 'reversal'])) {
      return PaymentStatus.reversed;
    }
    if (_containsAny(lower, [
      'success',
      'successful',
      'credited',
      'debited',
      'paid',
      'received',
    ])) {
      return PaymentStatus.success;
    }
    return PaymentStatus.success;
  }

  static String? _extractCounterparty(String text, PaymentDirection direction) {
    final patterns = <RegExp>[
      if (direction == PaymentDirection.incoming)
        RegExp(
          r'\b(?:received from|from)\s+([a-z0-9@._&\-\s]{2,80}?)(?=(?:\s+(?:via|using|on|at|for|to|in|upi|imps|neft|rtgs|txn|utr|rrn|reference|note|credited|debited|sent|received|paid|transferred)\b)|[,.|;:]|$)',
          caseSensitive: false,
        ),
      if (direction == PaymentDirection.outgoing)
        RegExp(
          r'\b(?:paid to|sent to|to)\s+([a-z0-9@._&\-\s]{2,80}?)(?=(?:\s+(?:via|using|on|at|for|in|upi|imps|neft|rtgs|credited|debited|sent|received|paid|transferred)\b)|[,.|;:]|$)',
          caseSensitive: false,
        ),
      RegExp(
        r'\b([a-z0-9@._&\-\s]{2,80}?)\s+(?:has sent|has paid|has transferred)\s+(?:₹|rs\.?|inr)?\s*[0-9][0-9,]*(?:\.[0-9]{1,2})?',
        caseSensitive: false,
      ),
      RegExp(
        r'\b(?:payment from|money received from)\s+([a-z0-9@._&\-\s]{2,80}?)(?=(?:\s+(?:via|using|on|at|for|to|in|upi|imps|neft|rtgs)\b)|[,.|;:]|$)',
        caseSensitive: false,
      ),
      if (direction == PaymentDirection.incoming)
        RegExp(
          r'\b([a-z0-9@._&\-\s]{2,80}?)\s+(?:paid you|paid|sent you|sent)\s+(?:₹|rs\.?|inr)?\s*[0-9][0-9,]*(?:\.[0-9]{1,2})?',
          caseSensitive: false,
        ),
    ];

    final candidate = _firstGroup(text, patterns);
    if (candidate == null) {
      return _firstMatch(text, [_upiId]);
    }

    final cleaned = _normalize(candidate)
        .replaceAll(
          RegExp(
            r'\b(?:upi|imps|neft|rtgs|payment|transfer|transaction)\b',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll(
          RegExp(
            r'\b(?:has sent|has paid|has transferred)\b',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned.isEmpty ? null : cleaned;
  }

  static String? _firstGroup(String text, List<RegExp> patterns) {
    for (final pattern in patterns) {
      final match = pattern.firstMatch(text);
      final group = match?.group(1)?.trim();
      if (group != null && group.isNotEmpty) {
        return group;
      }
    }
    return null;
  }

  static String? _firstMatch(String text, List<RegExp> patterns) {
    for (final pattern in patterns) {
      final match = pattern.firstMatch(text);
      final value = match?.group(0)?.trim();
      if (value != null && value.isNotEmpty) {
        return value;
      }
    }
    return null;
  }

  static bool _containsAny(String text, List<String> values) {
    return values.any(text.contains);
  }

  static String _normalize(String? value) {
    if (value == null) {
      return '';
    }
    return value
        .replaceAll('\u200b', '')
        .replaceAll('\n', ' | ')
        .replaceAll('\r', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }
}
