import 'package:flutter/foundation.dart';
import 'payment_store.dart';

class PaymentHistoryController extends ChangeNotifier {
  PaymentHistoryController({required this.store, required this.synchronize});
  final PaymentStore store;
  final Future<void> Function() synchronize;
  PaymentHistoryPage history = const PaymentHistoryPage();
  bool loading = true;
  bool syncing = false;
  String? storageError;
  String? syncError;
  int _limit = 50;
  int _generation = 0;
  bool _disposed = false;
  Future<void>? _syncing;
  bool get hasMore => history.payments.length < history.total;

  Future<void> reload() async {
    final generation = ++_generation;
    try {
      final page = await store.readHistory(limit: _limit);
      if (_disposed || generation != _generation) return;
      if (page.ownerId != await store.ownerId) return;
      if (_disposed || generation != _generation) return;
      history = page;
      storageError = null;
    } catch (_) {
      if (_disposed || generation != _generation) return;
      storageError = 'Unable to read saved payments. Please try again.';
    }
    if (_disposed || generation != _generation) return;
    loading = false;
    notifyListeners();
  }

  Future<void> loadMore() async {
    _limit += 50;
    await reload();
  }

  Future<void> sync() =>
      _syncing ??= _sync().whenComplete(() => _syncing = null);

  Future<void> _sync() async {
    syncing = true;
    syncError = null;
    if (!_disposed) notifyListeners();
    try {
      await synchronize();
    } catch (_) {
      syncError =
          'Sync unavailable. Saved payments are still available offline. We will retry automatically.';
    } finally {
      syncing = false;
      await reload();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}
