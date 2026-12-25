import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/partner_help_client.dart';

class _FakeUser extends Fake implements User {
  final String _uid;
  int tokenCalls = 0;
  bool lastForceRefresh = false;

  _FakeUser(this._uid);

  @override
  String get uid => _uid;

  @override
  Future<String?> getIdToken([bool forceRefresh = false]) async {
    tokenCalls++;
    lastForceRefresh = forceRefresh;
    return forceRefresh ? 'refreshed-token' : 'initial-token';
  }
}

class _FakeFirebaseAuth extends Fake implements FirebaseAuth {
  final User? _user;

  _FakeFirebaseAuth(this._user);

  @override
  User? get currentUser => _user;
}

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  group('PartnerHelpClient', () {
    test('resolveEndpointUrl trims trailing slash on custom baseUrl', () {
      final client = PartnerHelpClient(
        baseUrl: 'https://example.test/api/',
        auth: _FakeFirebaseAuth(null),
      );
      expect(
        client.resolveEndpointUrl('requestPartnerHelp'),
        equals('https://example.test/api/requestPartnerHelp'),
      );
      client.dispose();
    });

    test('returns 401 without calling HTTP when user is signed out', () async {
      var httpCalls = 0;
      final client = PartnerHelpClient(
        baseUrl: 'https://example.test',
        auth: _FakeFirebaseAuth(null),
        httpClient: MockClient((_) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );

      final result = await client.requestPartnerHelp(
        familyId: 'fam-1',
        instanceId: 'I-1',
        scheduleId: 'S-1',
        targetUserId: 'user-b',
        taskTitle: 'Unload Dishwasher',
        scheduledDate: monday,
      );

      expect(result.success, isFalse);
      expect(result.statusCode, equals(401));
      expect(httpCalls, equals(0));
      client.dispose();
    });

    test(
      'requestPartnerHelp posts authenticated JSON payload and parses response',
      () async {
        final user = _FakeUser('user-a');
        late http.Request capturedRequest;

        final client = PartnerHelpClient(
          baseUrl: 'https://example.test',
          auth: _FakeFirebaseAuth(user),
          httpClient: MockClient((request) async {
            capturedRequest = request;
            return http.Response(
              jsonEncode({
                'success': true,
                'pushSentCount': 2,
                'alreadyPending': false,
                'request': {
                  'id': 'H-1',
                  'familyId': 'fam-1',
                  'instanceId': 'I-1',
                  'scheduleId': 'S-1',
                  'taskTitle': 'Unload Dishwasher',
                  'scheduledDate': '2026-12-28',
                  'isFamilyTask': true,
                  'requestedByUserId': 'user-a',
                  'requestedByName': 'Alex',
                  'targetUserId': 'user-b',
                  'targetUserName': 'Sarah',
                  'reason': 'running_behind',
                  'note': 'Stuck in traffic',
                  'status': 'pending',
                  'createdAt': '2026-12-28T16:00:00.000Z',
                },
              }),
              201,
            );
          }),
        );

        final response = await client.requestPartnerHelp(
          familyId: 'fam-1',
          instanceId: 'I-1',
          scheduleId: 'S-1',
          targetUserId: 'user-b',
          taskTitle: 'Unload Dishwasher',
          scheduledDate: monday,
          estimatedDurationMinutes: 20,
          isFamilyTask: true,
          reason: PartnerHelpReason.runningBehind,
          note: '  Stuck in traffic  ',
        );

        expect(response.success, isTrue);
        expect(response.statusCode, equals(201));
        expect(response.pushSentCount, equals(2));
        expect(response.alreadyPending, isFalse);
        expect(response.request?.id, equals('H-1'));
        expect(response.request?.note, equals('Stuck in traffic'));

        expect(
          capturedRequest.url.toString(),
          equals('https://example.test/requestPartnerHelp'),
        );
        expect(
          capturedRequest.headers['Authorization'],
          equals('Bearer initial-token'),
        );
        final decodedBody =
            jsonDecode(capturedRequest.body) as Map<String, dynamic>;
        expect(decodedBody['familyId'], equals('fam-1'));
        expect(decodedBody['targetUserId'], equals('user-b'));
        expect(decodedBody['estimatedDurationMinutes'], equals(20));
        expect(decodedBody['reason'], equals('running_behind'));
        expect(decodedBody['note'], equals('Stuck in traffic'));
        client.dispose();
      },
    );

    test(
      'respondPartnerHelp refreshes Firebase ID token and retries once on 401',
      () async {
        final user = _FakeUser('user-b');
        final authHeaders = <String?>[];

        final client = PartnerHelpClient(
          baseUrl: 'https://example.test',
          auth: _FakeFirebaseAuth(user),
          httpClient: MockClient((request) async {
            authHeaders.add(request.headers['Authorization']);
            if (authHeaders.length == 1) {
              return http.Response(jsonEncode({'error': 'expired'}), 401);
            }
            return http.Response(
              jsonEncode({'success': true, 'pushSentCount': 1}),
              200,
            );
          }),
        );

        final response = await client.respondPartnerHelp(
          familyId: 'fam-1',
          requestId: 'H-1',
          action: 'accept',
        );

        expect(response.success, isTrue);
        expect(response.statusCode, equals(200));
        expect(
          authHeaders,
          equals(['Bearer initial-token', 'Bearer refreshed-token']),
        );
        expect(user.lastForceRefresh, isTrue);
        client.dispose();
      },
    );

    test('handles HTTP failure payloads cleanly', () async {
      final user = _FakeUser('user-b');
      final client = PartnerHelpClient(
        baseUrl: 'https://example.test',
        auth: _FakeFirebaseAuth(user),
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({'error': 'Help request already resolved'}),
            409,
          ),
        ),
      );

      final response = await client.respondPartnerHelp(
        familyId: 'fam-1',
        requestId: 'H-1',
        action: 'decline',
      );

      expect(response.success, isFalse);
      expect(response.statusCode, equals(409));
      expect(response.error, equals('Help request already resolved'));
      client.dispose();
    });
  });
}
