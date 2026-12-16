import 'dart:async';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'payment_backend.dart';
import 'payment_store.dart';
import 'supabase_settings.dart';

class PaymentAuthGate extends StatefulWidget {
  const PaymentAuthGate({super.key, required this.child});
  final Widget child;
  @override
  State<PaymentAuthGate> createState() => _PaymentAuthGateState();
}

class _PaymentAuthGateState extends State<PaymentAuthGate>
    with WidgetsBindingObserver {
  final _email = TextEditingController();
  final _password = TextEditingController();
  StreamSubscription<AuthState>? _subscription;
  bool _signedIn = false;
  String? _ownerId;
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!isSupabaseConfigured) {
      _loading = false;
      return;
    }
    _subscription = Supabase.instance.client.auth.onAuthStateChange.listen(
      (_) {
        unawaited(_refresh());
      },
      onError: (Object error, StackTrace stack) {
        // A retryable token refresh failure must not interrupt cached viewing.
        unawaited(_refresh());
      },
    );
    unawaited(_refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && isSupabaseConfigured) {
      unawaited(_refresh());
    }
  }

  Future<void> _refresh() async {
    final owner = await (await PaymentStore.instance).ownerId;
    if (!mounted) {
      return;
    }
    setState(() {
      _signedIn =
          owner != null &&
          owner == Supabase.instance.client.auth.currentUser?.id;
      _ownerId = _signedIn ? owner : null;
      _loading = false;
    });
  }

  Future<void> _signIn() async {
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await PaymentBackendClient.instance.signIn(_email.text, _password.text);
      _password.clear();
      await _refresh();
    } on AuthException catch (error) {
      if (mounted) {
        setState(() {
          _error = error.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = 'Unable to sign in. Check your connection and try again.';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _submitting = false;
        });
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _subscription?.cancel();
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_signedIn) {
      return KeyedSubtree(key: ValueKey(_ownerId), child: widget.child);
    }
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: !isSupabaseConfigured
                ? const Text(
                    'Payment Tracker needs configuration. Follow the project setup instructions to connect your account.',
                  )
                : AutofillGroup(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          'Payment Tracker',
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          'Sign in with the same owner account used on your dashboard.',
                        ),
                        const SizedBox(height: 24),
                        TextField(
                          controller: _email,
                          decoration: const InputDecoration(labelText: 'Email'),
                          keyboardType: TextInputType.emailAddress,
                          autofillHints: const [AutofillHints.username],
                          enabled: !_submitting,
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          controller: _password,
                          decoration: const InputDecoration(
                            labelText: 'Password',
                          ),
                          obscureText: true,
                          autofillHints: const [AutofillHints.password],
                          enabled: !_submitting,
                          onSubmitted: (_) {
                            if (!_submitting) {
                              _signIn();
                            }
                          },
                        ),
                        const SizedBox(height: 16),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Text(
                              _error!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                        FilledButton(
                          onPressed: _submitting ? null : _signIn,
                          child: Text(_submitting ? 'Signing in…' : 'Sign in'),
                        ),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
