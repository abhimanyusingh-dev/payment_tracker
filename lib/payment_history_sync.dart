import 'payment_store.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Future<List<Map<String, dynamic>>> fetchSupabasePaymentPage(
  SupabaseClient client,
  Session session,
  String owner,
  String? afterId,
  int limit,
) async {
  if (client.auth.currentUser?.id != owner || session.user.id != owner) {
    throw StateError('Payment history account changed');
  }
  var query = client
      .from('payment_events')
      .select()
      .eq('owner_id', owner)
      .eq('received', true);
  if (afterId != null) query = query.gt('id', afterId);
  return await query
      .order('id', ascending: true)
      .limit(limit)
      .setHeader('Authorization', 'Bearer ${session.accessToken}')
      .timeout(const Duration(seconds: 30));
}

typedef FetchPaymentPage =
    Future<List<Map<String, dynamic>>> Function(
      String owner,
      String? afterId,
      int limit,
    );

/// Downloads immutable ID pages, including older receipts and status changes.
/// Each committed page is usable offline, even if the next request fails.
class PaymentHistorySync {
  PaymentHistorySync({
    required this.store,
    required this.fetchPage,
    this.pageSize = 250,
    DateTime Function()? clock,
  }) : assert(pageSize > 0),
       clock = clock ?? DateTime.now;
  final PaymentStore store;
  final FetchPaymentPage fetchPage;
  final int pageSize;
  final DateTime Function() clock;

  Future<void> pull(String owner) async {
    String? cursor;
    while (true) {
      if (await store.ownerId != owner) {
        throw StateError('Payment history account changed');
      }
      final rows = await fetchPage(owner, cursor, pageSize);
      if (rows.isNotEmpty) {
        final next = rows.last['id']?.toString() ?? '';
        if (next.isEmpty || (cursor != null && next.compareTo(cursor) <= 0)) {
          throw StateError('Payment history cursor did not advance');
        }
        cursor = next;
      }
      if (!await store.cacheRemotePage(owner, rows)) {
        throw StateError('Payment history account changed');
      }
      if (rows.length < pageSize) {
        if (!await store.completeHistorySync(owner, clock())) {
          throw StateError('Payment history account changed');
        }
        return;
      }
    }
  }
}

/// Alias pages are read before history, including old receipts and queued keys.
Future<void> fetchAndCachePaymentAliases(
  SupabaseClient client,
  Session session,
  PaymentStore store,
) async {
  final owner = session.user.id;
  String? cursor;
  while (true) {
    if (client.auth.currentUser?.id != owner || await store.ownerId != owner) {
      throw StateError('Payment history account changed');
    }
    var query = client
        .from('payment_key_aliases')
        .select()
        .eq('owner_id', owner);
    if (cursor != null) query = query.gt('alias_key', cursor);
    final rows = await query
        .order('alias_key')
        .limit(250)
        .setHeader('Authorization', 'Bearer ${session.accessToken}')
        .timeout(const Duration(seconds: 30));
    if (!await store.cacheAliases(owner, rows)) {
      throw StateError('Payment history account changed');
    }
    if (rows.length < 250) return;
    final next = rows.last['alias_key'] as String;
    if (cursor != null && next.compareTo(cursor) <= 0) {
      throw StateError('Alias cursor did not advance');
    }
    cursor = next;
  }
}
