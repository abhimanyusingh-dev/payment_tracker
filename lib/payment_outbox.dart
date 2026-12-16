import 'payment_notification.dart';
import 'payment_store.dart';

/// Transport is injected so recovery can be tested against real local storage.
class PaymentOutbox {
  PaymentOutbox({
    required this.store,
    required this.upload,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;
  final PaymentStore store;
  final Future<void> Function(PaymentNotification) upload;
  final DateTime Function() clock;

  Future<void> drain(String owner) async {
    for (var i = 0; i < 50; i++) {
      if (await store.ownerId != owner) {
        return;
      }
      final job = await store.claim(owner, clock());
      if (job == null) {
        return;
      }
      try {
        if (await store.ownerId != owner) {
          await store.retry(job, clock());
          return;
        }
        await upload(job.payment);
        await store.acknowledge(job);
      } catch (_) {
        await store.retry(job, clock());
        return;
      }
    }
  }
}
