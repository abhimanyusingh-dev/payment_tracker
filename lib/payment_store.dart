import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'payment_notification.dart';

/// Shared by UI and headless engines. SQLite transactions serialize writers.
class PaymentStore {
  PaymentStore(this.database);
  final Database database;
  Future<T> _transaction<T>(Future<T> Function(Transaction) action) =>
      _retryBusy(() => database.transaction(action));

  // A short native wait plus asynchronous retries lets another engine finish
  // its transaction, including when both connections share a native worker.
  static Future<T> _retryBusy<T>(Future<T> Function() operation) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await operation();
      } on DatabaseException catch (error) {
        final code = error.getResultCode();
        final locked = code != null && ((code & 255) == 5 || (code & 255) == 6);
        if (!locked || attempt >= 9) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 25 * (attempt + 1)));
      }
    }
  }

  static Future<PaymentStore>? _instance;

  static Future<PaymentStore> get instance => _instance ??= open();

  static Future<PaymentStore> open({
    DatabaseFactory? factory,
    String? location,
    bool singleInstance = true,
  }) async {
    final dbFactory = factory ?? databaseFactory;
    final dbPath =
        location ??
        path.join(await dbFactory.getDatabasesPath(), 'payment_tracker.db');
    final db = await dbFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 4,
        singleInstance: singleInstance,
        onConfigure: (db) async {
          // This PRAGMA returns a result row. Android's SQLiteDatabase rejects
          // result-producing statements passed through execute/execSQL.
          await db.rawQuery('PRAGMA busy_timeout = 50');
          await db.rawQuery('PRAGMA journal_mode = WAL');
        },
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE app_session (id INTEGER PRIMARY KEY CHECK (id = 1), owner_id TEXT NOT NULL, session_json TEXT NOT NULL)',
          );
          await db.execute('''CREATE TABLE payment_outbox (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          owner_id TEXT NOT NULL,
          fingerprint TEXT NOT NULL,
          payment_json TEXT NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          next_attempt_at INTEGER NOT NULL DEFAULT 0,
          lease_until INTEGER NOT NULL DEFAULT 0,
          UNIQUE(owner_id, fingerprint)
        )''');
          await db.execute(
            'CREATE INDEX payment_outbox_due_idx ON payment_outbox(owner_id, next_attempt_at, lease_until)',
          );
          await _createAliases(db);
          await _createHistory(db);
          await _createDiagnostics(db);
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 4) await _createAliases(db);
          if (oldVersion < 2) await _createHistory(db);
          if (oldVersion < 3) await _createDiagnostics(db);
        },
      ),
    );
    return PaymentStore(db);
  }

  static Future<void> _createAliases(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS payment_key_aliases (
      owner_id TEXT NOT NULL, alias_key TEXT NOT NULL, canonical_key TEXT NOT NULL,
      PRIMARY KEY(owner_id, alias_key)
    )''');
  }

  /// Server-verified mappings merge saved history without mutating leased jobs.
  Future<bool> cacheAliases(String owner, List<Map<String, dynamic>> rows) =>
      _transaction((txn) async {
        final active = await txn.query(
          'app_session',
          where: 'id = 1 AND owner_id = ?',
          whereArgs: [owner],
        );
        if (active.isEmpty) return false;
        for (final row in rows) {
          if (row['owner_id'] != owner ||
              row['alias_key'] is! String ||
              row['canonical_key'] is! String ||
              row['alias_key'] == row['canonical_key']) {
            throw StateError('Invalid payment alias');
          }
          final alias = row['alias_key'] as String;
          final canonical = row['canonical_key'] as String;
          await txn.insert('payment_key_aliases', {
            'owner_id': owner,
            'alias_key': alias,
            'canonical_key': canonical,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
          final history = await txn.query(
            'payment_history',
            where: 'owner_id = ? AND transaction_key = ?',
            whereArgs: [owner, alias],
          );
          if (history.isNotEmpty) {
            final payment = PaymentNotification.fromMap(
              jsonDecode(history.single['payment_json'] as String) as Map,
            );
            await _saveHistory(txn, owner, payment);
            await txn.delete(
              'payment_history',
              where: 'owner_id = ? AND transaction_key = ?',
              whereArgs: [owner, alias],
            );
          }
        }
        return true;
      });

  static Future<void> _createDiagnostics(Database db) async {
    await db.execute('''CREATE TABLE phonepe_diagnostic_outbox (
      id TEXT NOT NULL,
      owner_id TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      attempts INTEGER NOT NULL DEFAULT 0,
      next_attempt_at INTEGER NOT NULL DEFAULT 0,
      lease_until INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(owner_id, id)
    )''');
  }

  Future<bool> enqueueDiagnostic(Map<String, dynamic> record) =>
      _transaction((txn) async {
        final sessions = await txn.query(
          'app_session',
          columns: ['owner_id'],
          where: 'id = 1',
        );
        if (sessions.isEmpty) return false;
        await txn.rawDelete(
          '''DELETE FROM phonepe_diagnostic_outbox
          WHERE owner_id = ? AND rowid IN (
            SELECT rowid FROM phonepe_diagnostic_outbox WHERE owner_id = ?
            ORDER BY rowid DESC LIMIT -1 OFFSET 4999)''',
          [sessions.single['owner_id'], sessions.single['owner_id']],
        );
        await txn.insert('phonepe_diagnostic_outbox', {
          'id': record['id'],
          'owner_id': sessions.single['owner_id'],
          'payload_json': jsonEncode(record),
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        return true;
      });

  Future<Map<String, Object?>?> claimDiagnostic(String owner, DateTime now) =>
      _transaction((txn) async {
        final time = now.millisecondsSinceEpoch;
        final rows = await txn.query(
          'phonepe_diagnostic_outbox',
          where: 'owner_id = ? AND next_attempt_at <= ? AND lease_until <= ?',
          whereArgs: [owner, time, time],
          orderBy: 'rowid',
          limit: 1,
        );
        if (rows.isEmpty) return null;
        final row = rows.single;
        await txn.update(
          'phonepe_diagnostic_outbox',
          {'lease_until': time + const Duration(minutes: 2).inMilliseconds},
          where: 'owner_id = ? AND id = ?',
          whereArgs: [owner, row['id']],
        );
        return row;
      });

  Future<void> acknowledgeDiagnostic(String id, String owner) async {
    await _transaction(
      (txn) => txn.delete(
        'phonepe_diagnostic_outbox',
        where: 'owner_id = ? AND id = ?',
        whereArgs: [owner, id],
      ),
    );
  }

  Future<void> retryDiagnostic(Map<String, Object?> job, DateTime now) async {
    final attempts = job['attempts'] as int;
    final delay = min(900, 5 * pow(2, min(attempts, 8)).toInt());
    await _transaction(
      (txn) => txn.update(
        'phonepe_diagnostic_outbox',
        {
          'attempts': attempts + 1,
          'next_attempt_at': now
              .add(Duration(seconds: delay))
              .millisecondsSinceEpoch,
          'lease_until': 0,
        },
        where: 'owner_id = ? AND id = ?',
        whereArgs: [job['owner_id'], job['id']],
      ),
    );
  }

  static Future<void> _createHistory(Database db) async {
    await db.execute('''CREATE TABLE payment_history (
      owner_id TEXT NOT NULL,
      transaction_key TEXT NOT NULL,
      payment_json TEXT NOT NULL,
      received_at INTEGER NOT NULL,
      PRIMARY KEY(owner_id, transaction_key)
    )''');
    await db.execute(
      'CREATE INDEX payment_history_date_idx ON payment_history(owner_id, received_at DESC, transaction_key DESC)',
    );
    await db.execute('''CREATE TABLE payment_history_sync (
      owner_id TEXT PRIMARY KEY,
      last_synced_at TEXT NOT NULL
    )''');
    await db.execute(
      'ALTER TABLE payment_outbox ADD COLUMN transaction_key TEXT',
    );
    await db.execute(
      'CREATE INDEX payment_outbox_transaction_idx ON payment_outbox(owner_id, transaction_key)',
    );
    // SQLite runs onUpgrade inside a transaction: retain the old session/jobs
    // and make every pending payment visible before the first network request.
    for (final job in await db.query('payment_outbox', orderBy: 'id')) {
      final payment = PaymentNotification.fromMap(
        jsonDecode(job['payment_json'] as String) as Map,
      );
      await db.update(
        'payment_outbox',
        {'transaction_key': payment.transactionKey},
        where: 'id = ?',
        whereArgs: [job['id']],
      );
      await _saveHistory(db, job['owner_id'] as String, payment);
    }
  }

  static Future<void> _saveHistory(
    DatabaseExecutor db,
    String owner,
    PaymentNotification payment, {
    bool remote = false,
  }) async {
    final aliases = await db.query(
      'payment_key_aliases',
      columns: ['canonical_key'],
      where: 'owner_id = ? AND alias_key = ?',
      whereArgs: [owner, payment.transactionKey],
    );
    if (aliases.isNotEmpty) {
      payment = PaymentNotification.fromMap({
        ...payment.toMap(),
        'transactionKey': aliases.single['canonical_key'],
      });
    }
    final existing = await db.query(
      'payment_history',
      where: 'owner_id = ? AND transaction_key = ?',
      whereArgs: [owner, payment.transactionKey],
    );
    var merged = payment;
    if (existing.isNotEmpty) {
      final previous = PaymentNotification.fromMap(
        jsonDecode(existing.single['payment_json'] as String) as Map,
      );
      final newerStatus = payment.status.priority > previous.status.priority;
      final useIncoming =
          newerStatus ||
          (remote && payment.status.priority == previous.status.priority);
      final values = (useIncoming ? payment : previous).toMap();
      if (!remote) {
        values['amount'] = previous.amount ?? payment.amount;
        values['currency'] = previous.currency ?? payment.currency;
      }
      // Match server ingestion: a later status alert is still the same receipt.
      values['receivedAt'] =
          (previous.receivedAt.isBefore(payment.receivedAt)
                  ? previous.receivedAt
                  : payment.receivedAt)
              .toUtc()
              .toIso8601String();
      for (final key in [
        'counterparty',
        'upiId',
        'transactionId',
        'referenceId',
        'note',
        'maskedAccount',
      ]) {
        if ((values[key]?.toString() ?? '').isEmpty) {
          values[key] = (useIncoming ? previous : payment).toMap()[key];
        }
      }
      merged = PaymentNotification.fromMap(values);
    }
    await db.insert('payment_history', {
      'owner_id': owner,
      'transaction_key': merged.transactionKey,
      'payment_json': jsonEncode(merged.toMap()),
      'received_at': merged.receivedAt.millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<PaymentHistoryPage> readHistory({int limit = 50}) =>
      _transaction((txn) async {
        final sessions = await txn.query(
          'app_session',
          columns: ['owner_id'],
          where: 'id = 1',
        );
        if (sessions.isEmpty) return const PaymentHistoryPage();
        final owner = sessions.single['owner_id'] as String;
        final rows = await txn.rawQuery(
          '''SELECT h.payment_json, EXISTS(
      SELECT 1 FROM payment_outbox o LEFT JOIN payment_key_aliases a
      ON a.owner_id = o.owner_id AND a.alias_key = o.transaction_key
      WHERE o.owner_id = h.owner_id AND coalesce(a.canonical_key, o.transaction_key) = h.transaction_key
    ) AS pending FROM payment_history h WHERE h.owner_id = ?
    ORDER BY h.received_at DESC, h.transaction_key DESC LIMIT ?''',
          [owner, limit],
        );
        final total =
            Sqflite.firstIntValue(
              await txn.rawQuery(
                'SELECT COUNT(*) FROM payment_history WHERE owner_id = ?',
                [owner],
              ),
            ) ??
            0;
        final pending =
            Sqflite.firstIntValue(
              await txn.rawQuery(
                'SELECT COUNT(*) FROM payment_outbox WHERE owner_id = ?',
                [owner],
              ),
            ) ??
            0;
        final sync = await txn.query(
          'payment_history_sync',
          where: 'owner_id = ?',
          whereArgs: [owner],
        );
        return PaymentHistoryPage(
          ownerId: owner,
          total: total,
          pendingCount: pending,
          lastSyncedAt: sync.isEmpty
              ? null
              : DateTime.parse(sync.single['last_synced_at'] as String),
          payments: rows
              .map(
                (row) => SavedPayment(
                  PaymentNotification.fromMap(
                    jsonDecode(row['payment_json'] as String) as Map,
                  ),
                  pendingUpload: row['pending'] == 1,
                ),
              )
              .toList(),
        );
      });

  Future<bool> cacheRemotePage(String owner, List<Map<String, dynamic>> rows) =>
      _transaction((txn) async {
        final active = await txn.query(
          'app_session',
          where: 'id = 1 AND owner_id = ?',
          whereArgs: [owner],
        );
        if (active.isEmpty) return false;
        for (final row in rows) {
          if (row['owner_id'] != owner) {
            throw StateError('Payment history owner mismatch');
          }
          if (row['superseded_by'] != null) {
            await txn.delete(
              'payment_history',
              where: 'owner_id = ? AND transaction_key = ?',
              whereArgs: [owner, row['transaction_key']],
            );
            continue;
          }
          await _saveHistory(
            txn,
            owner,
            PaymentNotification.fromBackend(row),
            remote: true,
          );
        }
        return true;
      });

  Future<bool> completeHistorySync(String owner, DateTime now) =>
      _transaction((txn) async {
        final active = await txn.query(
          'app_session',
          where: 'id = 1 AND owner_id = ?',
          whereArgs: [owner],
        );
        if (active.isEmpty) return false;
        await txn.insert('payment_history_sync', {
          'owner_id': owner,
          'last_synced_at': now.toUtc().toIso8601String(),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        return true;
      });

  Future<String?> readSession() async {
    final rows = await database.query(
      'app_session',
      columns: ['session_json'],
      where: 'id = 1',
    );
    return rows.isEmpty ? null : rows.single['session_json'] as String;
  }

  Future<String?> get ownerId async {
    final rows = await database.query(
      'app_session',
      columns: ['owner_id'],
      where: 'id = 1',
    );
    return rows.isEmpty ? null : rows.single['owner_id'] as String;
  }

  /// Only an explicit successful login can activate capture for an account.
  Future<void> activateSession(Session session) => _transaction(
    (txn) => txn.insert('app_session', {
      'id': 1,
      'owner_id': session.user.id,
      'session_json': jsonEncode(session.toJson()),
    }, conflictAlgorithm: ConflictAlgorithm.replace),
  );

  Future<void> clearSession() async {
    await _transaction((txn) => txn.delete('app_session'));
  }

  /// A late token-refresh callback must not resurrect a signed-out account.
  Future<bool> persistSession(String value) async {
    final session = Session.fromJson(jsonDecode(value) as Map<String, dynamic>);
    if (session == null) {
      return false;
    }
    return _transaction((txn) async {
      final rows = await txn.query(
        'app_session',
        where: 'id = 1 AND owner_id = ?',
        whereArgs: [session.user.id],
      );
      if (rows.isEmpty) {
        return false;
      }
      final existing = Session.fromJson(
        jsonDecode(rows.single['session_json'] as String)
            as Map<String, dynamic>,
      );
      if ((existing?.expiresAt ?? 0) > (session.expiresAt ?? 0)) {
        return false;
      }
      await txn.update(
        'app_session',
        {'session_json': value},
        where: 'id = 1 AND owner_id = ?',
        whereArgs: [session.user.id],
      );
      return true;
    });
  }

  Future<void> clearSessionIfMatches(String value) async {
    await _transaction(
      (txn) => txn.delete(
        'app_session',
        where: 'id = 1 AND session_json = ?',
        whereArgs: [value],
      ),
    );
  }

  Future<bool> enqueue(PaymentNotification payment) async {
    final encoded = jsonEncode(payment.toMap());
    return _transaction((txn) async {
      final owners = await txn.query(
        'app_session',
        columns: ['owner_id'],
        where: 'id = 1',
      );
      if (owners.isEmpty) {
        return false;
      }
      await txn.insert('payment_outbox', {
        'owner_id': owners.single['owner_id'],
        'fingerprint': sha256.convert(utf8.encode(encoded)).toString(),
        'payment_json': encoded,
        'transaction_key': payment.transactionKey,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await _saveHistory(txn, owners.single['owner_id'] as String, payment);
      return true;
    });
  }

  /// Immutable jobs + a lease prevent an acknowledgement deleting a newer update.
  Future<PendingPayment?> claim(String owner, DateTime now) =>
      _transaction((txn) async {
        final time = now.millisecondsSinceEpoch;
        final rows = await txn.query(
          'payment_outbox',
          where: 'owner_id = ? AND next_attempt_at <= ? AND lease_until <= ?',
          whereArgs: [owner, time, time],
          orderBy: 'id',
          limit: 1,
        );
        if (rows.isEmpty) {
          return null;
        }
        final row = rows.single;
        await txn.update(
          'payment_outbox',
          {'lease_until': time + const Duration(minutes: 2).inMilliseconds},
          where: 'id = ?',
          whereArgs: [row['id']],
        );
        return PendingPayment(
          row['id'] as int,
          owner,
          row['attempts'] as int,
          PaymentNotification.fromMap(
            jsonDecode(row['payment_json'] as String) as Map,
          ),
        );
      });

  Future<void> acknowledge(PendingPayment job) async {
    await _transaction(
      (txn) => txn.delete(
        'payment_outbox',
        where: 'id = ? AND owner_id = ?',
        whereArgs: [job.id, job.ownerId],
      ),
    );
  }

  Future<void> retry(PendingPayment job, DateTime now) async {
    final delay = min(900, 5 * pow(2, min(job.attempts, 8)).toInt());
    await _transaction(
      (txn) => txn.update(
        'payment_outbox',
        {
          'attempts': job.attempts + 1,
          'next_attempt_at': now
              .add(Duration(seconds: delay))
              .millisecondsSinceEpoch,
          'lease_until': 0,
        },
        where: 'id = ? AND owner_id = ?',
        whereArgs: [job.id, job.ownerId],
      ),
    );
  }

  Future<int> pendingCount(String owner) async =>
      Sqflite.firstIntValue(
        await database.rawQuery(
          'SELECT COUNT(*) FROM payment_outbox WHERE owner_id = ?',
          [owner],
        ),
      ) ??
      0;
}

class SavedPayment {
  const SavedPayment(this.payment, {required this.pendingUpload});
  final PaymentNotification payment;
  final bool pendingUpload;
}

class PaymentHistoryPage {
  const PaymentHistoryPage({
    this.ownerId,
    this.payments = const [],
    this.total = 0,
    this.pendingCount = 0,
    this.lastSyncedAt,
  });
  final String? ownerId;
  final List<SavedPayment> payments;
  final int total;
  final int pendingCount;
  final DateTime? lastSyncedAt;
}

class PendingPayment {
  const PendingPayment(this.id, this.ownerId, this.attempts, this.payment);
  final int id;
  final String ownerId;
  final int attempts;
  final PaymentNotification payment;
}

class PaymentSessionStorage extends LocalStorage {
  PaymentSessionStorage();
  String? _lastSession;
  @override
  Future<void> initialize() async {
    await PaymentStore.instance;
  }

  @override
  Future<bool> hasAccessToken() async => await accessToken() != null;
  @override
  Future<String?> accessToken() async =>
      _lastSession = await (await PaymentStore.instance).readSession();
  @override
  Future<void> persistSession(String value) async {
    if (await (await PaymentStore.instance).persistSession(value)) {
      _lastSession = value;
    }
  }

  @override
  Future<void> removePersistedSession() async {
    final value = _lastSession;
    if (value != null) {
      await (await PaymentStore.instance).clearSessionIfMatches(value);
    }
    _lastSession = null;
  }
}
