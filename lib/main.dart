import 'dart:async';

import 'package:flutter/material.dart';

import 'payment_backend.dart';
import 'payment_notification.dart';
import 'payment_history_controller.dart';
import 'payment_store.dart';
import 'payment_sync.dart';
import 'supabase_settings.dart';
import 'auth_gate.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (isSupabaseConfigured) {
    await PaymentBackendClient.instance.initialize();
  }
  runApp(const PaymentTrackerApp());
}

class PaymentTrackerApp extends StatelessWidget {
  const PaymentTrackerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Payment Tracker',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0F766E),
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF5F7FA),
      ),
      home: const PaymentAuthGate(child: PaymentFeedScreen()),
    );
  }
}

class PaymentFeedScreen extends StatefulWidget {
  const PaymentFeedScreen({super.key});

  @override
  State<PaymentFeedScreen> createState() => _PaymentFeedScreenState();
}

class _PaymentFeedScreenState extends State<PaymentFeedScreen>
    with WidgetsBindingObserver {
  static const Duration _watchdogInterval = Duration(seconds: 30);
  static const Duration _healthHeartbeatInterval = Duration(minutes: 15);
  PaymentHistoryController? _history;
  StreamSubscription<PaymentNotification>? _subscription;
  Timer? _watchdogTimer;
  ListenerState _listenerState = ListenerState.inactive;
  bool _booting = true;
  bool _watchdogRunning = false;
  bool _checking = false;
  int _queuedCount = 0;
  DateTime? _lastHealthLogAt;
  DateTime? _lastHistoryAttempt;
  bool _historyLoadFailed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    PaymentSync.ensureUiBridge();
    _subscription = PaymentSync.payments.listen((_) {
      unawaited(_history?.reload());
    });
    unawaited(_loadHistory());
    _startWatchdog();
  }

  Future<void> _loadHistory() async {
    try {
      final store = await PaymentStore.instance;
      if (!mounted) return;
      _history = PaymentHistoryController(
        store: store,
        synchronize: PaymentBackendClient.instance.syncHistory,
      )..addListener(_historyChanged);
      await _history!.reload();
      if (mounted) unawaited(_syncHistory());
    } catch (_) {
      if (mounted) setState(() => _historyLoadFailed = true);
    }
  }

  void _historyChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _syncHistory() async {
    final history = _history;
    if (history == null) return;
    _lastHistoryAttempt = DateTime.now();
    await history.sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_history?.reload());
      unawaited(_syncHistory());
    }
  }

  @override
  void dispose() {
    _watchdogTimer?.cancel();
    _subscription?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _history?.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await _history?.reload();
    await Future.wait([_checkListenerHealth(), _syncHistory()]);
  }

  void _startWatchdog() {
    if (_watchdogRunning) {
      return;
    }
    _watchdogRunning = true;
    _watchdogTimer = Timer.periodic(_watchdogInterval, (_) {
      unawaited(_checkListenerHealth());
    });
    unawaited(_checkListenerHealth());
  }

  Future<void> _checkListenerHealth() async {
    if (_checking) {
      return;
    }
    _checking = true;
    try {
      await _history?.reload();
      if ((_lastHistoryAttempt == null ||
              DateTime.now().difference(_lastHistoryAttempt!) >=
                  const Duration(minutes: 5)) &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(_syncHistory());
      }
      final state = await PaymentSync.startListening();
      final pending = await PaymentBackendClient.instance.pendingCount();
      unawaited(PaymentBackendClient.instance.flush());
      if (!mounted) {
        return;
      }
      setState(() {
        _listenerState = state;
        _queuedCount = pending;
        _booting = false;
      });
      final now = DateTime.now();
      if (_lastHealthLogAt == null ||
          now.difference(_lastHealthLogAt!) >= _healthHeartbeatInterval) {
        await _recordServiceHealth(state.name);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _listenerState = ListenerState.inactive;
          _booting = false;
        });
      }
    } finally {
      _checking = false;
    }
  }

  Future<void> _signOut() async {
    await PaymentBackendClient.instance.signOut();
    await PaymentSync.stopListening();
  }

  Future<void> _recordServiceHealth(String outcome, {String? reason}) async {
    _lastHealthLogAt = DateTime.now();
    await PaymentBackendClient.instance.logServiceHealth(
      outcome: outcome,
      reason: reason,
    );
  }

  Future<void> _openPermissionSettings() async {
    await PaymentSync.openPermissionSettings();
  }

  String _statusText() {
    switch (_listenerState) {
      case ListenerState.listening:
        return 'Listening for payment notifications';
      case ListenerState.permissionRequired:
        return 'Notification access is required';
      case ListenerState.unsupported:
        return 'Android only feature';
      case ListenerState.inactive:
        return 'Listener is not running';
    }
  }

  Color _statusColor(BuildContext context) {
    switch (_listenerState) {
      case ListenerState.listening:
        return const Color(0xFF0F766E);
      case ListenerState.permissionRequired:
        return const Color(0xFFB45309);
      case ListenerState.unsupported:
        return Theme.of(context).colorScheme.outline;
      case ListenerState.inactive:
        return const Color(0xFF334155);
    }
  }

  @override
  Widget build(BuildContext context) {
    final history = _history;
    final payments = history?.history.payments ?? const <SavedPayment>[];
    final total = history?.history.total ?? 0;
    final queuedCount = history?.history.pendingCount ?? _queuedCount;

    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: <Color>[
              Color(0xFF071A2B),
              Color(0xFF0F3D46),
              Color(0xFFF5F7FA),
            ],
            stops: <double>[0.0, 0.34, 1.0],
          ),
        ),
        child: SafeArea(
          child: CustomScrollView(
            slivers: <Widget>[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text(
                        'Payment Tracker',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 32,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.6,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Extracts payment details from PhonePe, Paytm, and Google Pay notifications.',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.78),
                          fontSize: 14,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        '$queuedCount payment${queuedCount == 1 ? '' : 's'} waiting to sync',
                        style: const TextStyle(color: Colors.white),
                      ),
                      TextButton(
                        onPressed: _signOut,
                        child: const Text(
                          'Sign out',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                      const SizedBox(height: 20),
                      _StatusCard(
                        label: _statusText(),
                        count: total,
                        accentColor: _statusColor(context),
                        booting: _booting,
                        onActionPressed:
                            _listenerState == ListenerState.permissionRequired
                            ? _openPermissionSettings
                            : _bootstrap,
                        actionLabel:
                            _listenerState == ListenerState.permissionRequired
                            ? 'Open access'
                            : 'Refresh',
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Saved payment history',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        history?.syncing == true
                            ? 'Syncing with Supabase…'
                            : history?.history.lastSyncedAt == null
                            ? 'Saved on this phone. Connect to download your existing payments.'
                            : 'Last synced: ${_PaymentCard._formatDate(history!.history.lastSyncedAt!)}',
                        style: const TextStyle(color: Colors.white),
                      ),
                      if (history?.syncError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            history!.syncError!,
                            style: const TextStyle(color: Color(0xFFFFD87A)),
                          ),
                        ),
                      if (history?.storageError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            history!.storageError!,
                            style: const TextStyle(color: Color(0xFFFFD87A)),
                          ),
                        ),
                      TextButton.icon(
                        onPressed: history == null || history.syncing
                            ? null
                            : _syncHistory,
                        icon: const Icon(Icons.sync),
                        label: const Text('Sync payments'),
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white,
                        ),
                      ),
                      Text(
                        'Showing ${payments.length} of $total saved payments · available offline',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),
              if (_historyLoadFailed)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: TextButton(
                      onPressed: () {
                        setState(() => _historyLoadFailed = false);
                        unawaited(_loadHistory());
                      },
                      child: const Text(
                        'Unable to open saved payments. Tap to retry.',
                      ),
                    ),
                  ),
                )
              else if (history == null || history.loading)
                const SliverToBoxAdapter(
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (payments.isEmpty)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: _EmptyState(
                      listenerState: _listenerState,
                      onGrantAccess: _openPermissionSettings,
                      onRetry: _bootstrap,
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                  sliver: SliverList.separated(
                    itemCount: payments.length,
                    separatorBuilder: (context, index) =>
                        const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      final saved = payments[index];
                      return _PaymentCard(
                        payment: saved.payment,
                        pendingUpload: saved.pendingUpload,
                      );
                    },
                  ),
                ),
              if (history?.hasMore == true)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: FilledButton.tonal(
                      onPressed: history!.loadMore,
                      child: const Text('Load older payments'),
                    ),
                  ),
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.label,
    required this.count,
    required this.accentColor,
    required this.booting,
    required this.onActionPressed,
    required this.actionLabel,
  });

  final String label;
  final int count;
  final Color accentColor;
  final bool booting;
  final VoidCallback onActionPressed;
  final String actionLabel;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.18),
            blurRadius: 30,
            offset: const Offset(0, 14),
          ),
        ],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              color: accentColor.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(18),
            ),
            child: Icon(
              booting ? Icons.hourglass_top_rounded : Icons.notifications,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '$count payment${count == 1 ? '' : 's'} saved on this phone',
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.78),
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton.tonal(
                  onPressed: onActionPressed,
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: const Color(0xFF0F172A),
                  ),
                  child: Text(actionLabel),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.listenerState,
    required this.onGrantAccess,
    required this.onRetry,
  });

  final ListenerState listenerState;
  final VoidCallback onGrantAccess;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final title = switch (listenerState) {
      ListenerState.permissionRequired => 'Allow notification access',
      ListenerState.unsupported => 'Run on Android',
      ListenerState.inactive => 'Waiting for payment notifications',
      ListenerState.listening => 'No payment notifications yet',
    };

    final message = switch (listenerState) {
      ListenerState.permissionRequired =>
        'Grant notification listener access so the app can read payment alerts from PhonePe, Paytm, and Google Pay.',
      ListenerState.unsupported =>
        'The notification listener works only on Android devices.',
      ListenerState.inactive =>
        'Once a payment alert arrives, we will parse the amount, sender, receiver, UPI ID, and transaction reference here.',
      ListenerState.listening =>
        'No saved payments yet. Sync to download your existing payments, or wait for a new payment notification.',
    };

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            title,
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: Color(0xFF0F172A),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            message,
            style: const TextStyle(
              fontSize: 14,
              height: 1.45,
              color: Color(0xFF475569),
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: <Widget>[
              FilledButton(onPressed: onRetry, child: const Text('Retry')),
              if (listenerState == ListenerState.permissionRequired)
                OutlinedButton(
                  onPressed: onGrantAccess,
                  child: const Text('Open settings'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PaymentCard extends StatelessWidget {
  const _PaymentCard({required this.payment, this.pendingUpload = false});

  final PaymentNotification payment;
  final bool pendingUpload;

  Color _chipColor(PaymentStatus status) {
    return switch (status) {
      PaymentStatus.success => const Color(0xFF0F766E),
      PaymentStatus.failed => const Color(0xFFB91C1C),
      PaymentStatus.pending => const Color(0xFFB45309),
      PaymentStatus.reversed => const Color(0xFF7C3AED),
      PaymentStatus.unknown => const Color(0xFF334155),
    };
  }

  IconData _directionIcon(PaymentDirection direction) {
    return switch (direction) {
      PaymentDirection.incoming => Icons.call_received_rounded,
      PaymentDirection.outgoing => Icons.call_made_rounded,
      PaymentDirection.unknown => Icons.payments_rounded,
    };
  }

  @override
  Widget build(BuildContext context) {
    final accent = _chipColor(payment.status);

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: const Color(0xFF0F172A).withValues(alpha: 0.08),
            blurRadius: 24,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(_directionIcon(payment.direction), color: accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      payment.appName,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      payment.formattedAmount,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF0F172A),
                        letterSpacing: -0.4,
                      ),
                    ),
                  ],
                ),
              ),
              _Chip(label: payment.statusLabel, color: accent),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              _Chip(
                label: pendingUpload ? 'Waiting to upload' : 'Synced',
                color: pendingUpload
                    ? const Color(0xFFB45309)
                    : const Color(0xFF0F766E),
              ),
              _Chip(
                label: payment.directionLabel,
                color: const Color(0xFF0F766E),
              ),
              if ((payment.counterparty ?? '').isNotEmpty)
                _Chip(
                  label: payment.counterparty!,
                  color: const Color(0xFF334155),
                ),
              if ((payment.upiId ?? '').isNotEmpty)
                _Chip(label: payment.upiId!, color: const Color(0xFF0F172A)),
            ],
          ),
          const SizedBox(height: 14),
          _InfoRow(label: 'Received', value: _formatDate(payment.receivedAt)),
          if ((payment.transactionId ?? '').isNotEmpty)
            _InfoRow(label: 'Transaction', value: payment.transactionId!),
          if ((payment.referenceId ?? '').isNotEmpty)
            _InfoRow(label: 'Reference', value: payment.referenceId!),
          if ((payment.maskedAccount ?? '').isNotEmpty)
            _InfoRow(label: 'Account', value: payment.maskedAccount!),
          if ((payment.note ?? '').isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              payment.note!,
              style: const TextStyle(
                fontSize: 13,
                height: 1.45,
                color: Color(0xFF475569),
              ),
            ),
          ],
          if (payment.rawTitle.isNotEmpty ||
              payment.rawBody.isNotEmpty) ...<Widget>[
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (payment.rawTitle.isNotEmpty) ...<Widget>[
                    const Text(
                      'Notification title',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                        color: Color(0xFF64748B),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      payment.rawTitle,
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1.35,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  if (payment.rawBody.isNotEmpty) ...<Widget>[
                    const Text(
                      'Notification body',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                        color: Color(0xFF64748B),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      payment.rawBody,
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1.35,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _formatDate(DateTime value) {
    final local = value.toLocal();
    final hour = local.hour % 12 == 0 ? 12 : local.hour % 12;
    final minute = local.minute.toString().padLeft(2, '0');
    final period = local.hour >= 12 ? 'PM' : 'AM';
    final day = local.day.toString().padLeft(2, '0');
    final month = local.month.toString().padLeft(2, '0');
    return '$day/$month/${local.year} $hour:$minute $period';
  }
}

class _Chip extends StatelessWidget {
  const _Chip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 90,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: Color(0xFF64748B),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 13,
                height: 1.35,
                color: Color(0xFF0F172A),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
