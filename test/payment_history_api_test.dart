import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:payment_tracker/payment_history_sync.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'payment_outbox_test.dart' as fixtures;

Session apiSession({bool expired = false}) {
  String encode(Map<String, Object> data) =>
      base64Url.encode(utf8.encode(jsonEncode(data))).replaceAll('=', '');
  return Session(
    accessToken:
        '${encode({'alg': 'HS256'})}.${encode({'sub': 'owner-a', 'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + (expired ? -3600 : 3600)})}.test-signature',
    tokenType: 'bearer',
    refreshToken: 'test-refresh-token',
    user: fixtures.session('owner-a').user,
  );
}

void main() {
  test(
    'the real Dart SDK sends owner-scoped immutable cursor pages with a pinned token',
    () async {
      final requests = <http.Request>[];
      final httpClient = MockClient((request) async {
        requests.add(request);
        return http.Response(
          '[{"id":"id-2","owner_id":"owner-a"}]',
          200,
          headers: {'Content-Type': 'application/json'},
          request: request,
        );
      });
      final client = SupabaseClient(
        'https://payments.example.test',
        'public-test-key',
        httpClient: httpClient,
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );
      try {
        final session = apiSession();
        await client.auth.recoverSession(jsonEncode(session.toJson()));
        final rows = await fetchSupabasePaymentPage(
          client,
          session,
          'owner-a',
          'id-1',
          250,
        );
        expect(rows.single['id'], 'id-2');
        final request = requests.single;
        expect(request.url.path, '/rest/v1/payment_events');
        expect(request.url.queryParameters['owner_id'], 'eq.owner-a');
        expect(request.url.queryParameters['received'], 'eq.true');
        expect(request.url.queryParameters['id'], 'gt.id-1');
        expect(request.url.queryParameters['order'], 'id.asc.nullslast');
        expect(request.url.queryParameters['limit'], '250');
        expect(
          request.headers['Authorization'],
          'Bearer ${session.accessToken}',
        );
        await expectLater(
          fetchSupabasePaymentPage(client, session, 'owner-b', null, 250),
          throwsStateError,
        );
        expect(requests.length, 1);
      } finally {
        await client.dispose();
      }
    },
  );

  test(
    'an expired cached login survives an offline refresh and recovers after reconnection',
    () async {
      var online = false;
      final firstAttempt = Completer<void>();
      final renewed = apiSession();
      final client = GoTrueClient(
        url: 'https://payments.example.test/auth/v1',
        autoRefreshToken: true,
        httpClient: MockClient((request) async {
          if (!firstAttempt.isCompleted) firstAttempt.complete();
          if (!online) throw const SocketException('offline');
          return http.Response(
            jsonEncode(renewed.toJson()),
            200,
            headers: {'Content-Type': 'application/json'},
            request: request,
          );
        }),
      );
      final errors = <Object>[];
      final subscription = client.onAuthStateChange.listen(
        (_) {},
        onError: errors.add,
      );
      try {
        final persisted = jsonEncode(apiSession(expired: true).toJson());
        // This is the same local restoration sequence used by supabase_flutter.
        await client.setInitialSession(persisted);
        final recovery = client.recoverSession(persisted);
        await firstAttempt.future;
        expect(client.currentUser?.id, 'owner-a');
        expect(client.currentSession, isNotNull);
        online = true;
        await recovery;
        expect(client.currentSession!.isExpired, isFalse);
        expect(client.currentUser?.id, 'owner-a');
      } finally {
        await subscription.cancel();
        client.dispose();
      }
    },
  );
}
