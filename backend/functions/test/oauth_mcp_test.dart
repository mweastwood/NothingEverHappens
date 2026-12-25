import 'dart:convert';

import 'package:core/core.dart';
import 'package:functions/src/handlers/mcp_handler.dart';
import 'package:functions/src/handlers/oauth_handlers.dart';
import 'package:functions/src/interop/firebase_functions.dart';
import 'package:functions/src/services/oauth_service.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

Future<void> _seedPlannerFixture(MockFirestoreDatabase db) async {
  await db.collection('users').doc('user-alice').set({
    'familyId': 'fam-1',
    'timeZoneOffsetMinutes': 0,
  });
  await db.collection('users').doc('user-bob').set({
    'familyId': 'fam-1',
    'timeZoneOffsetMinutes': 0,
  });

  final settings = UserSettings(
    hoursAvailable: 8.0,
    planningBufferRatio: 0.0,
    timeBlocks: const [
      DailyTimeBlock(
        id: 'sleep',
        label: 'Sleep',
        category: TimeBlockCategory.sleep,
        protection: TimeBlockProtection.hard,
        startMinute: 22 * 60,
        endMinute: 7 * 60,
      ),
      DailyTimeBlock(
        id: 'work',
        label: 'Work',
        category: TimeBlockCategory.work,
        protection: TimeBlockProtection.hard,
        startMinute: 9 * 60,
        endMinute: 17 * 60,
      ),
      DailyTimeBlock(
        id: 'fun',
        label: 'Fun & Recharge',
        category: TimeBlockCategory.fun,
        protection: TimeBlockProtection.soft,
        startMinute: 20 * 60,
        endMinute: 22 * 60,
      ),
    ],
  );
  await db
      .collection('users')
      .doc('user-alice')
      .collection('settings')
      .doc('agile')
      .set(settings.toJson());
  await db
      .collection('users')
      .doc('user-bob')
      .collection('settings')
      .doc('agile')
      .set(settings.toJson());

  await db.collection('families').doc('fam-1').set({
    'name': 'Eastwood Family',
    'members': {
      'user-alice': {
        'displayName': 'Alice',
        'email': 'alice@example.com',
        'role': 'parent',
      },
      'user-bob': {
        'displayName': 'Bob',
        'email': 'bob@example.com',
        'role': 'parent',
      },
    },
  });

  final sched = TaskSchedule(
    id: 'S-1',
    title: 'Deep Clean Kitchen',
    description: '',
    priority: TaskPriority.medium,
    estimatedDuration: const Duration(minutes: 90),
    overbookPolicy: OverbookPolicy.punt,
    schedules: [
      OneOffSchedule(
        id: 'R-1',
        date: const CivilDay(year: 2026, month: 12, day: 28),
        startRelativeTime: const RelativeTime(dayOffset: 0, hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 21, minute: 0),
      ),
    ],
  );
  await db
      .collection('users')
      .doc('user-alice')
      .collection('tasks')
      .doc('S-1')
      .set(sched.toFirestore());

  final inst = TaskInstance(
    id: 'I-1',
    scheduleId: 'S-1',
    ruleId: 'R-1',
    title: 'Deep Clean Kitchen',
    description: '',
    scheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
    startRelativeTime: const RelativeTime(dayOffset: 0, hour: 8, minute: 0),
    dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 21, minute: 0),
    priority: TaskPriority.medium,
    status: TaskStatus.pending,
    updatedAt: DateTime.utc(2026, 12, 28, 9, 0),
  );
  await db
      .collection('users')
      .doc('user-alice')
      .collection('instances')
      .doc('I-1')
      .set(inst.toFirestore());
}

void main() {
  const origin = 'https://nothing-ever-happens-prod.web.app';
  const googleRedirect =
      'https://oauth-redirect.googleusercontent.com/r/nothing-ever-happens-test';
  const codeVerifier = 'dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk_1234567890';
  final codeChallenge = OAuthService.pkceS256Challenge(codeVerifier);

  group('OAuth 2.1 + PKCE + DCR + Security Hardening', () {
    late MockFirestoreDatabase db;
    late MockAuthService auth;
    final fixedNow = DateTime.utc(2026, 12, 28, 19, 30);

    setUp(() async {
      db = MockFirestoreDatabase();
      auth = MockAuthService();
      await _seedPlannerFixture(db);
    });

    test('resolvePublicOrigin rejects spoofed hosts and invalid protocols', () {
      final spoofed = resolvePublicOrigin(
        TestHttpRequest(
          method: 'GET',
          path: '/.well-known/oauth-authorization-server',
          headers: {
            'x-forwarded-host': 'evil.example.com',
            'x-forwarded-proto': 'javascript',
          },
        ),
        projectIdOverride: 'nothing-ever-happens-prod',
        allowLoopbackOverride: false,
      );
      expect(spoofed, 'https://nothing-ever-happens-prod.web.app');

      final localhostEvil = resolvePublicOrigin(
        TestHttpRequest(
          method: 'GET',
          path: '/.well-known/oauth-authorization-server',
          headers: {'x-forwarded-host': 'localhost.evil.com'},
        ),
        projectIdOverride: 'nothing-ever-happens-prod',
        allowLoopbackOverride: true,
      );
      expect(localhostEvil, 'https://nothing-ever-happens-prod.web.app');

      final firebaseApp = resolvePublicOrigin(
        TestHttpRequest(
          method: 'GET',
          path: '/.well-known/oauth-authorization-server',
          headers: {
            'x-forwarded-host': 'nothing-ever-happens-prod.firebaseapp.com'
          },
        ),
        projectIdOverride: 'nothing-ever-happens-prod',
        allowLoopbackOverride: false,
      );
      expect(firebaseApp, 'https://nothing-ever-happens-prod.firebaseapp.com');

      final emulatorLoopback = resolvePublicOrigin(
        TestHttpRequest(
          method: 'GET',
          path: '/.well-known/oauth-authorization-server',
          headers: {
            'x-forwarded-host': '127.0.0.1:5000',
            'x-forwarded-proto': 'javascript',
          },
        ),
        projectIdOverride: 'nothing-ever-happens-prod',
        allowLoopbackOverride: true,
      );
      expect(emulatorLoopback, 'http://127.0.0.1:5000');
    });

    test(
        'isAllowedRedirectUri blocks traversal, userinfo, non-443 ports, and backslashes',
        () {
      final oauth = OAuthService(db);
      expect(oauth.isAllowedRedirectUri(googleRedirect), isTrue);
      expect(
        oauth.isAllowedRedirectUri(
          'https://oauth-redirect-sandbox.googleusercontent.com/a/proj',
        ),
        isTrue,
      );
      expect(
        oauth.isAllowedRedirectUri('http://127.0.0.1:8765/callback'),
        isTrue,
      );
      expect(
        oauth.isAllowedRedirectUri('http://localhost:3000/cb'),
        isTrue,
      );

      // Attack vectors
      expect(
        oauth.isAllowedRedirectUri(
          'https://oauth-redirect.googleusercontent.com/r/%2e%2e/other',
        ),
        isFalse,
      );
      expect(
        oauth.isAllowedRedirectUri(
          'https://@oauth-redirect.googleusercontent.com/r/x',
        ),
        isFalse,
      );
      expect(
        oauth.isAllowedRedirectUri(
          'https://oauth-redirect.googleusercontent.com:8443/r/x',
        ),
        isFalse,
      );
      expect(
        oauth.isAllowedRedirectUri(
          'https://oauth-redirect.googleusercontent.com/r/',
        ),
        isFalse,
      );
      expect(
        oauth.isAllowedRedirectUri(
          r'https://oauth-redirect.googleusercontent.com/r\..\evil',
        ),
        isFalse,
      );
      expect(
        oauth.isAllowedRedirectUri('https://evil.example.com/r/x'),
        isFalse,
      );
    });

    test(
        'discovery metadata advertises RFC 9728 and RFC 8414 endpoints (including /mcp subpaths)',
        () async {
      for (final path in [
        '/.well-known/oauth-protected-resource',
        '/.well-known/oauth-protected-resource/mcp',
      ]) {
        final prmRes = TestHttpResponse();
        await handleOAuthServer(
          TestHttpRequest(method: 'GET', path: path),
          prmRes,
          db: db,
          originOverride: origin,
        );
        expect(prmRes.statusCode, 200);
        expect(prmRes.responseData['resource'], '$origin/mcp');
        expect(prmRes.responseData['authorization_servers'], [origin]);
      }

      for (final path in [
        '/.well-known/oauth-authorization-server',
        '/.well-known/oauth-authorization-server/mcp',
      ]) {
        final asmRes = TestHttpResponse();
        await handleOAuthServer(
          TestHttpRequest(method: 'GET', path: path),
          asmRes,
          db: db,
          originOverride: origin,
        );
        expect(asmRes.statusCode, 200);
        expect(asmRes.responseData['issuer'], origin);
        expect(asmRes.responseData['registration_endpoint'],
            '$origin/oauth/register');
        expect(
            asmRes.responseData['code_challenge_methods_supported'], ['S256']);
      }
    });

    test('DCR validates grant_types, response_types, and redirect allowlist',
        () async {
      final badRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/register',
          body: {
            'client_name': 'Evil App',
            'redirect_uris': ['https://evil.example.com/callback'],
          },
        ),
        badRes,
        db: db,
        originOverride: origin,
      );
      expect(badRes.statusCode, 400);
      expect(badRes.responseData['error'], 'invalid_redirect_uri');

      final badRespType = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/register',
          body: {
            'redirect_uris': [googleRedirect],
            'response_types': ['token'],
          },
        ),
        badRespType,
        db: db,
        originOverride: origin,
      );
      expect(badRespType.statusCode, 400);

      final authCodeOnly = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/register',
          body: {
            'client_name': 'Gemini Connected App',
            'redirect_uris': [googleRedirect, 'http://127.0.0.1:8765/callback'],
            'grant_types': ['authorization_code'],
            'response_types': ['code'],
          },
        ),
        authCodeOnly,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(authCodeOnly.statusCode, 201);
      expect(authCodeOnly.responseData['grant_types'], ['authorization_code']);
    });

    test(
        'full OAuth 2.1 PKCE flow with server-stored request_id, persistent refresh preserving grantedScopes, RFC 8707 resource check, code-replay revocation, and RFC 7009 revocation',
        () async {
      // 1. Register client
      final regRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/register',
          body: {
            'client_name': 'Gemini',
            'redirect_uris': [googleRedirect],
          },
        ),
        regRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final clientId = regRes.responseData['client_id'] as String;

      // 2a. Duplicate query param (List) returns 400 invalid_request instead of 500
      final dupQueryRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'GET',
          path: '/oauth/authorize',
          query: {
            'response_type': 'code',
            'client_id': [clientId, 'other'],
            'redirect_uri': googleRedirect,
          },
        ),
        dupQueryRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(dupQueryRes.statusCode, 400);
      expect(dupQueryRes.responseData['error'], 'invalid_request');

      // 2b. GET /oauth/authorize -> 302 to /oauth/consent?request_id=... (no spoofable params)
      final authzRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'GET',
          path: '/oauth/authorize',
          query: {
            'response_type': 'code',
            'client_id': clientId,
            'redirect_uri': googleRedirect,
            'code_challenge': codeChallenge,
            'code_challenge_method': 'S256',
            'scope': 'mcp:read mcp:write',
            'state': 'xyz-state',
            'resource': '$origin/mcp',
          },
        ),
        authzRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(authzRes.statusCode, 302);
      final consentUri = Uri.parse(authzRes.redirectedTo!);
      expect(consentUri.path, '/oauth/consent');
      expect(consentUri.queryParameters.keys, equals(['request_id']));
      final requestId = consentUri.queryParameters['request_id']!;

      // 2c. GET /oauth/authorize/request returns server-verified consent metadata
      final reqLookup = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'GET',
          path: '/oauth/authorize/request',
          query: {'request_id': requestId},
        ),
        reqLookup,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(reqLookup.statusCode, 200);
      expect(reqLookup.responseData['client_name'], 'Gemini');
      expect(reqLookup.responseData['scopes'], ['mcp:read', 'mcp:write']);

      // 3. POST /oauth/approve with Firebase Auth Bearer token consumes request_id
      final approveRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/approve',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'request_id': requestId, 'approved': true},
        ),
        approveRes,
        db: db,
        auth: auth,
        originOverride: origin,
        now: fixedNow,
      );
      expect(approveRes.statusCode, 200);
      final callbackUri =
          Uri.parse(approveRes.responseData['redirectUrl'] as String);
      expect(callbackUri.queryParameters['state'], 'xyz-state');
      final authCode = callbackUri.queryParameters['code']!;
      expect(authCode, startsWith('neh_code_'));

      // Reusing request_id is rejected
      final approveReplay = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/approve',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'request_id': requestId, 'approved': true},
        ),
        approveReplay,
        db: db,
        auth: auth,
        originOverride: origin,
        now: fixedNow,
      );
      expect(approveReplay.statusCode, 400);

      // 4a. Wrong RFC 8707 resource rejected with invalid_target
      final badResTarget = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          body: {
            'grant_type': 'authorization_code',
            'code': authCode,
            'redirect_uri': googleRedirect,
            'client_id': clientId,
            'code_verifier': codeVerifier,
            'resource': 'https://other-api.example.com/mcp',
          },
        ),
        badResTarget,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(badResTarget.statusCode, 400);
      expect(badResTarget.responseData['error'], 'invalid_target');

      // 4b. Wrong PKCE verifier rejected
      final badPkceRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          body:
              'grant_type=authorization_code&code=$authCode&redirect_uri=${Uri.encodeQueryComponent(googleRedirect)}&client_id=$clientId&code_verifier=wrong_verifier_value_that_is_at_least_43_chars_long',
        ),
        badPkceRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(badPkceRes.statusCode, 400);
      expect(badPkceRes.responseData['error'], 'invalid_grant');

      // 4c. Correct PKCE verifier via x-www-form-urlencoded succeeds
      final tokenRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          body:
              'grant_type=authorization_code&code=$authCode&redirect_uri=${Uri.encodeQueryComponent(googleRedirect)}&client_id=$clientId&code_verifier=$codeVerifier&resource=${Uri.encodeQueryComponent('$origin/mcp')}',
        ),
        tokenRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(tokenRes.statusCode, 200);
      expect(tokenRes.headers['cache-control'], 'no-store');
      final accessToken1 = tokenRes.responseData['access_token'] as String;
      final refreshToken1 = tokenRes.responseData['refresh_token'] as String;
      expect(accessToken1, startsWith('neh_at_'));
      expect(refreshToken1, startsWith('neh_rt_'));

      // 5a. Persistent refresh with narrowed scope succeeds AND preserves grantedScopes for later full refresh
      final narrowRefresh = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          body: {
            'grant_type': 'refresh_token',
            'refresh_token': refreshToken1,
            'client_id': clientId,
            'scope': 'mcp:read',
          },
        ),
        narrowRefresh,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 30)),
      );
      expect(narrowRefresh.statusCode, 200);
      expect(
          narrowRefresh.responseData['refresh_token'], equals(refreshToken1));
      expect(narrowRefresh.responseData['scope'], 'mcp:read');

      // 5b. Subsequent refresh without narrowed scope regains original mcp:read mcp:write
      final fullRefresh = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          body: {
            'grant_type': 'refresh_token',
            'refresh_token': refreshToken1,
            'client_id': clientId,
          },
        ),
        fullRefresh,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 50)),
      );
      expect(fullRefresh.statusCode, 200);
      expect(fullRefresh.responseData['refresh_token'], equals(refreshToken1));
      expect(fullRefresh.responseData['scope'], 'mcp:read mcp:write');
      final accessToken2 = fullRefresh.responseData['access_token'] as String;
      expect(accessToken2, isNot(equals(accessToken1)));

      // 6. Revoke refresh token -> no-store header & access token immediately stops working
      final revokeRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/revoke',
          body: {'token': refreshToken1, 'client_id': clientId},
        ),
        revokeRes,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 55)),
      );
      expect(revokeRes.statusCode, 200);
      expect(revokeRes.headers['cache-control'], 'no-store');

      final mcpAfterRevoke = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $accessToken2'},
          body: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
        ),
        mcpAfterRevoke,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 56)),
      );
      expect(mcpAfterRevoke.statusCode, 401);
      expect(
        mcpAfterRevoke.headers['access-control-expose-headers'],
        contains('WWW-Authenticate'),
      );
      expect(
        mcpAfterRevoke.headers['www-authenticate'],
        contains(
            'resource_metadata="$origin/.well-known/oauth-protected-resource"'),
      );
    });

    test(
        'confidential client enforces client_secret on token exchange & revocation, and code replay revokes issued session',
        () async {
      final regRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/register',
          body: {
            'client_name': 'Confidential Gemini',
            'redirect_uris': [googleRedirect],
            'token_endpoint_auth_method': 'client_secret_basic',
          },
        ),
        regRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(regRes.statusCode, 201);
      final clientId = regRes.responseData['client_id'] as String;
      final clientSecret = regRes.responseData['client_secret'] as String;
      final basicAuth =
          'Basic ${base64Encode(utf8.encode('$clientId:$clientSecret'))}';

      final authzRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'GET',
          path: '/oauth/authorize',
          query: {
            'response_type': 'code',
            'client_id': clientId,
            'redirect_uri': googleRedirect,
            'code_challenge': codeChallenge,
            'code_challenge_method': 'S256',
          },
        ),
        authzRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final requestId =
          Uri.parse(authzRes.redirectedTo!).queryParameters['request_id']!;

      final approveRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/approve',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'request_id': requestId, 'approved': true},
        ),
        approveRes,
        db: db,
        auth: auth,
        originOverride: origin,
        now: fixedNow,
      );
      final authCode = Uri.parse(
        approveRes.responseData['redirectUrl'] as String,
      ).queryParameters['code']!;

      // Token exchange without client_secret fails with 401
      final unauthTok = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          body: {
            'grant_type': 'authorization_code',
            'code': authCode,
            'redirect_uri': googleRedirect,
            'client_id': clientId,
            'code_verifier': codeVerifier,
          },
        ),
        unauthTok,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(unauthTok.statusCode, 401);

      // Token exchange with Basic Auth succeeds
      final okTok = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          headers: {'authorization': basicAuth},
          body: {
            'grant_type': 'authorization_code',
            'code': authCode,
            'redirect_uri': googleRedirect,
            'code_verifier': codeVerifier,
          },
        ),
        okTok,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(okTok.statusCode, 200);
      final accessTok = okTok.responseData['access_token'] as String;
      final refreshTok = okTok.responseData['refresh_token'] as String;

      // Revocation omitting client_id / secret MUST fail with 401 for confidential client
      final unauthRevoke = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/revoke',
          body: {'token': refreshTok},
        ),
        unauthRevoke,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(unauthRevoke.statusCode, 401);
      expect(unauthRevoke.responseData['error'], 'invalid_client');

      // Replaying authCode revokes the previously issued session (OAuth 2.1 §4.1.2)
      final replayRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/token',
          headers: {'authorization': basicAuth},
          body: {
            'grant_type': 'authorization_code',
            'code': authCode,
            'redirect_uri': googleRedirect,
            'code_verifier': codeVerifier,
          },
        ),
        replayRes,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(seconds: 5)),
      );
      expect(replayRes.statusCode, 400);

      // Previously issued access token is now revoked!
      final mcpRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $accessTok'},
          body: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
        ),
        mcpRes,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(seconds: 10)),
      );
      expect(mcpRes.statusCode, 401);
    });

    test(
        'DELETE /oauth/sessions/<id> validates path segment, cleans up lookups, and direct Firestore delete prunes stale refresh lookup',
        () async {
      // Invalid path traversal segment rejected with 400
      final badSessionDel = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'DELETE',
          path: '/oauth/sessions/foo/bar',
          headers: {'authorization': 'Bearer user-alice'},
        ),
        badSessionDel,
        db: db,
        auth: auth,
        originOverride: origin,
        now: fixedNow,
      );
      expect(badSessionDel.statusCode, 400);

      // Mint PAT and revoke via DELETE /oauth/sessions/<tokenId>
      final patRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'POST',
          path: '/oauth/pat',
          headers: {'authorization': 'Bearer user-alice'},
          body: {
            'name': 'CLI',
            'scopes': ['mcp:read']
          },
        ),
        patRes,
        db: db,
        auth: auth,
        originOverride: origin,
        now: fixedNow,
      );
      final patId = patRes.responseData['tokenId'] as String;
      final patToken = patRes.responseData['token'] as String;

      final delRes = TestHttpResponse();
      await handleOAuthServer(
        TestHttpRequest(
          method: 'DELETE',
          path: '/oauth/sessions/${Uri.encodeComponent(patId)}',
          headers: {'authorization': 'Bearer user-alice'},
        ),
        delRes,
        db: db,
        auth: auth,
        originOverride: origin,
        now: fixedNow,
      );
      expect(delRes.statusCode, 200);

      final mcpAfterDel = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $patToken'},
          body: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
        ),
        mcpAfterDel,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(mcpAfterDel.statusCode, 401);

      // Direct Firestore deletion of an OAuth session doc invalidates both access & refresh and prunes lookup
      final oauth = OAuthService(db);
      final reg = await oauth.registerClient(
        {
          'client_name': 'DirectDel',
          'redirect_uris': [googleRedirect]
        },
        now: fixedNow,
      );
      final cid = reg.jsonBody!['client_id'] as String;
      final authz = await oauth.buildConsentRedirect(
        origin: origin,
        query: {
          'response_type': 'code',
          'client_id': cid,
          'redirect_uri': googleRedirect,
          'code_challenge': codeChallenge,
          'code_challenge_method': 'S256',
        },
        now: fixedNow,
      );
      final reqId =
          Uri.parse(authz.redirectUrl!).queryParameters['request_id']!;
      final app = await oauth.approveAuthorization(
        callerUid: 'user-alice',
        origin: origin,
        body: {'request_id': reqId, 'approved': true},
        now: fixedNow,
      );
      final code = Uri.parse(app.jsonBody!['redirectUrl'] as String)
          .queryParameters['code']!;
      final tok = await oauth.exchangeToken(
        origin: origin,
        body: {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': googleRedirect,
          'client_id': cid,
          'code_verifier': codeVerifier,
        },
        now: fixedNow,
      );
      final rt = tok.jsonBody!['refresh_token'] as String;
      final at = tok.jsonBody!['access_token'] as String;
      final refreshHash = OAuthService.sha256Hex(rt);
      final lookupSnap = await db
          .collection(OAuthService.colRefreshLookup)
          .doc(refreshHash)
          .get();
      final tokenId = lookupSnap.data()!['tokenId'] as String;

      // Simulate client deleting users/user-alice/oauthTokens/<tokenId> directly
      await db
          .collection('users')
          .doc('user-alice')
          .collection(OAuthService.subcolUserTokens)
          .doc(tokenId)
          .delete();

      expect(
        await oauth.verifyMcpBearerToken(bearerToken: at, now: fixedNow),
        isNull,
      );
      final refAfterDelete = await oauth.exchangeToken(
        origin: origin,
        body: {
          'grant_type': 'refresh_token',
          'refresh_token': rt,
          'client_id': cid
        },
        now: fixedNow,
      );
      expect(refAfterDelete.statusCode, 400);
      final prunedLookup = await db
          .collection(OAuthService.colRefreshLookup)
          .doc(refreshHash)
          .get();
      expect(prunedLookup.exists && prunedLookup.data() != null, isFalse);
    });
  });

  group('Streamable HTTP MCP Server', () {
    late MockFirestoreDatabase db;
    late MockAuthService auth;
    late MockMessagingService messaging;
    late OAuthService oauth;
    final fixedNow = DateTime.utc(2026, 12, 28, 19, 30);

    setUp(() async {
      db = MockFirestoreDatabase();
      auth = MockAuthService();
      messaging = MockMessagingService();
      oauth = OAuthService(db);
      await _seedPlannerFixture(db);
    });

    Future<String> mintPat(
      List<String> scopes, {
      String uid = 'user-alice',
    }) async {
      final res = await oauth.createPersonalAccessToken(
        callerUid: uid,
        body: {'name': 'CLI Test', 'scopes': scopes},
        now: fixedNow,
      );
      return res.jsonBody!['token'] as String;
    }

    test(
        'enforces HTTP methods (405/204), notifications (202), CORS headers, 401/403, and batch scope errors',
        () async {
      final getRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(method: 'GET', path: '/mcp'),
        getRes,
        db: db,
        originOverride: origin,
      );
      expect(getRes.statusCode, 405);
      expect(getRes.headers['allow'], contains('POST'));

      final delRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(method: 'DELETE', path: '/mcp'),
        delRes,
        db: db,
        originOverride: origin,
      );
      expect(delRes.statusCode, 204);

      final unauthRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          body: {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize'},
        ),
        unauthRes,
        db: db,
        originOverride: origin,
      );
      expect(unauthRes.statusCode, 401);
      expect(
        unauthRes.headers['access-control-expose-headers'],
        contains('WWW-Authenticate'),
      );
      expect(
        unauthRes.headers['www-authenticate'],
        contains('oauth-protected-resource'),
      );

      final readOnlyPat = await mintPat(['mcp:read']);

      // Any JSON-RPC notification omitting `id` returns HTTP 202
      final notifRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $readOnlyPat'},
          body: {'jsonrpc': '2.0', 'method': 'initialized'},
        ),
        notifRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(notifRes.statusCode, 202);

      // Single call missing scope -> 403 + WWW-Authenticate
      final forbiddenRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $readOnlyPat'},
          body: {
            'jsonrpc': '2.0',
            'id': 2,
            'method': 'tools/call',
            'params': {
              'name': 'complete_task',
              'arguments': {'instanceId': 'I-1'},
            },
          },
        ),
        forbiddenRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(forbiddenRes.statusCode, 403);
      expect(
        forbiddenRes.headers['www-authenticate'],
        contains('error="insufficient_scope"'),
      );
      expect(
        forbiddenRes.headers['www-authenticate'],
        contains('scope="mcp:write"'),
      );

      // Multi-item batch preserves earlier item results when a later item fails scope check
      final batchRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $readOnlyPat'},
          body: [
            {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
            {
              'jsonrpc': '2.0',
              'id': 2,
              'method': 'tools/call',
              'params': {
                'name': 'complete_task',
                'arguments': {'instanceId': 'I-1'},
              },
            },
          ],
        ),
        batchRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(batchRes.statusCode, 200);
      final batchList = batchRes.responseData as List;
      expect(batchList, hasLength(2));
      expect(batchList[0]['id'], 1);
      expect(batchList[0]['result'], isNotNull);
      expect(batchList[1]['id'], 2);
      expect(batchList[1]['error']['code'], -32003);
    });

    test(
        'confirm-first preview_replan -> apply_plan_proposal enforces selectedChangeIds, staleness (task & settings), cross-user ownership, expiry, and single-use replay',
        () async {
      final pat = await mintPat(['mcp:read', 'mcp:write', 'mcp:partner_help']);
      final bobPat = await mintPat(['mcp:read', 'mcp:write'], uid: 'user-bob');

      // initialize & tools/list annotations
      final initRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 1,
            'method': 'initialize',
            'params': {'protocolVersion': '2025-06-18'},
          },
        ),
        initRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(initRes.statusCode, 200);
      expect(initRes.responseData['result']['instructions'],
          contains('preview_replan'));

      final listRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
        ),
        listRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final tools = listRes.responseData['result']['tools'] as List;
      expect(tools.length, 13);

      // 1. preview_replan -> returns proposalToken without mutating I-1
      final previewRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 3,
            'method': 'tools/call',
            'params': {
              'name': 'preview_replan',
              'arguments': {'delayMinutes': 0, 'tzOffsetMinutes': 0},
            },
          },
        ),
        previewRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final previewPayload = previewRes.responseData['result']
          ['structuredContent'] as Map<String, dynamic>;
      expect(previewPayload['confirmFirstRequired'], isTrue);
      final token1 = previewPayload['proposalToken'] as String;

      // 2a. Cross-user application rejected without burning token1
      final bobApply = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $bobPat'},
          body: {
            'jsonrpc': '2.0',
            'id': 4,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {'proposalToken': token1},
            },
          },
        ),
        bobApply,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 1)),
      );
      expect(bobApply.responseData['result']['isError'], isTrue);
      expect(bobApply.responseData['result']['content'][0]['text'],
          contains('Forbidden'));

      // 2b. Bogus selectedChangeIds rejected cleanly WITHOUT burning token1
      final bogusSelection = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 5,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {
                'proposalToken': token1,
                'selectedChangeIds': ['bogus-id'],
              },
            },
          },
        ),
        bogusSelection,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 1)),
      );
      expect(bogusSelection.responseData['result']['isError'], isTrue);
      expect(bogusSelection.responseData['result']['content'][0]['text'],
          contains('Invalid selectedChangeIds'));

      // 2c. Expired proposal rejected
      final expiredApply = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 6,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {'proposalToken': token1},
            },
          },
        ),
        expiredApply,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 15)),
      );
      expect(expiredApply.responseData['result']['isError'], isTrue);
      expect(expiredApply.responseData['result']['content'][0]['text'],
          contains('expired'));

      // 2d. Mutating UserSettings after preview causes staleness rejection!
      final origSettingsSnap = await db
          .collection('users')
          .doc('user-alice')
          .collection('settings')
          .doc('agile')
          .get();
      final origSettings = Map<String, dynamic>.from(origSettingsSnap.data()!);
      await db
          .collection('users')
          .doc('user-alice')
          .collection('settings')
          .doc('agile')
          .set({...origSettings, 'hoursAvailable': 4.0});

      final staleSettingsApply = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 7,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {'proposalToken': token1},
            },
          },
        ),
        staleSettingsApply,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 1)),
      );
      expect(staleSettingsApply.responseData['result']['isError'], isTrue);
      expect(staleSettingsApply.responseData['result']['content'][0]['text'],
          contains('settings or time blocks changed'));

      // Restore settings, then mutate task I-1 updatedAt -> staleness rejection!
      await db
          .collection('users')
          .doc('user-alice')
          .collection('settings')
          .doc('agile')
          .set(origSettings);
      final instRef = db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-1');
      final origInst = Map<String, dynamic>.from((await instRef.get()).data()!);
      await instRef.set({
        ...origInst,
        'updatedAt': DateTime.utc(2026, 12, 28, 19, 31).toIso8601String(),
      });

      final staleTaskApply = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 8,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {'proposalToken': token1},
            },
          },
        ),
        staleTaskApply,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 1)),
      );
      expect(staleTaskApply.responseData['result']['isError'], isTrue);
      expect(staleTaskApply.responseData['result']['content'][0]['text'],
          contains('changed since preview'));

      // Restore original updatedAt and verify token1 was NOT burned by failed checks -> succeeds atomically!
      await instRef.set(origInst);
      final applyRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 9,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {'proposalToken': token1},
            },
          },
        ),
        applyRes,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 2)),
      );
      expect(applyRes.responseData['result']['isError'], isFalse);
      expect(
          applyRes.responseData['result']['structuredContent']['appliedCount'],
          1);

      final afterInst =
          TaskInstance.fromMap((await instRef.get()).data()!, id: 'I-1');
      expect(afterInst.scheduledDate,
          const CivilDay(year: 2026, month: 12, day: 29));
      expect(
        afterInst.originalScheduledDate,
        const CivilDay(year: 2026, month: 12, day: 28),
      );

      // Replaying already-applied proposalToken is rejected
      final replayApply = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 10,
            'method': 'tools/call',
            'params': {
              'name': 'apply_plan_proposal',
              'arguments': {'proposalToken': token1},
            },
          },
        ),
        replayApply,
        db: db,
        originOverride: origin,
        now: fixedNow.add(const Duration(minutes: 3)),
      );
      expect(replayApply.responseData['result']['isError'], isTrue);
      expect(replayApply.responseData['result']['content'][0]['text'],
          contains('already been applied'));
    });

    test(
        'supports all tools (create_task, non-parent guard, list_tasks individual mode, complete/uncomplete, set_day_block_override merge & fun default soft, get_time_blocks tz, help request lifecycle & ambiguity, resources, prompts)',
        () async {
      final pat = await mintPat(['mcp:read', 'mcp:write', 'mcp:partner_help']);
      final bobPat = await mintPat(
          ['mcp:read', 'mcp:write', 'mcp:partner_help'],
          uid: 'user-bob');

      // Non-parent cannot create family task
      await db.collection('families').doc('fam-1').set({
        'name': 'Eastwood Family',
        'members': {
          'user-alice': {
            'displayName': 'Alice',
            'email': 'alice@example.com',
            'role': 'parent',
          },
          'user-bob': {
            'displayName': 'Bob',
            'email': 'bob@example.com',
            'role': 'parent',
          },
          'user-kid': {
            'displayName': 'Bobby Jr',
            'email': 'kid@example.com',
            'role': 'non-parent',
          },
        },
      });
      await db.collection('users').doc('user-kid').set({
        'familyId': 'fam-1',
        'timeZoneOffsetMinutes': 0,
      });
      final kidPat = await mintPat(['mcp:read', 'mcp:write'], uid: 'user-kid');

      final kidFamCreate = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $kidPat'},
          body: {
            'jsonrpc': '2.0',
            'id': 9,
            'method': 'tools/call',
            'params': {
              'name': 'create_task',
              'arguments': {'title': 'Family Chore', 'isFamily': true},
            },
          },
        ),
        kidFamCreate,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(kidFamCreate.responseData['result']['isError'], isTrue);
      expect(kidFamCreate.responseData['result']['content'][0]['text'],
          contains('Only family parents'));

      // create_task + complete_task + uncomplete_task
      final createRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 10,
            'method': 'tools/call',
            'params': {
              'name': 'create_task',
              'arguments': {
                'title': 'Buy Groceries',
                'scheduledDate': '2026-12-28',
                'durationMinutes': 45,
                'priority': 'high',
                'overbookPolicy': 'mustDo',
              },
            },
          },
        ),
        createRes,
        db: db,
        auth: auth,
        messaging: messaging,
        originOverride: origin,
        now: fixedNow,
      );
      expect(createRes.responseData['result']['isError'], isFalse);
      final newInstanceId = createRes.responseData['result']
          ['structuredContent']['instanceId'] as String;

      final compRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 101,
            'method': 'tools/call',
            'params': {
              'name': 'complete_task',
              'arguments': {'instanceId': newInstanceId},
            },
          },
        ),
        compRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(compRes.responseData['result']['structuredContent']['status'],
          'completed');

      final uncompRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 102,
            'method': 'tools/call',
            'params': {
              'name': 'uncomplete_task',
              'arguments': {'instanceId': newInstanceId},
            },
          },
        ),
        uncompRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(uncompRes.responseData['result']['structuredContent']['status'],
          'pending');

      // list_tasks respects FamilyCompletionMode.individual
      final famIndivInst = TaskInstance(
        id: 'I-fam-indiv',
        scheduleId: 'S-fam-indiv',
        ruleId: 'R-1',
        title: 'Take Vitamins',
        description: '',
        scheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
        startRelativeTime: const RelativeTime(dayOffset: 0, hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 21, minute: 0),
        isFamily: true,
        familyCompletionMode: FamilyCompletionMode.individual,
        status: TaskStatus.pending,
        completedByUserIds: const ['user-alice'],
      );
      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-fam-indiv')
          .set(famIndivInst.toFirestore());

      final listPendingRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 103,
            'method': 'tools/call',
            'params': {
              'name': 'list_tasks',
              'arguments': {'date': '2026-12-28', 'status': 'pending'},
            },
          },
        ),
        listPendingRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final pendingIds = (listPendingRes.responseData['result']
              ['structuredContent']['tasks'] as List)
          .map((t) => t['instanceId'])
          .toList();
      expect(pendingIds, isNot(contains('I-fam-indiv')));

      // Ambiguous partner substring ("Bo" matches "Bob" and "Bobby Jr") returns error
      final ambiguousHelp = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 104,
            'method': 'tools/call',
            'params': {
              'name': 'ask_partner_for_help',
              'arguments': {
                'instanceId': newInstanceId,
                'targetPartner': 'Bo',
                'reason': 'custom',
              },
            },
          },
        ),
        ambiguousHelp,
        db: db,
        messaging: messaging,
        originOverride: origin,
        now: fixedNow,
      );
      expect(ambiguousHelp.responseData['result']['isError'], isTrue);
      expect(ambiguousHelp.responseData['result']['content'][0]['text'],
          contains('Ambiguous partner'));

      // Exact partner match ("Bob") succeeds -> list_help_requests -> respond_partner_help(accept)
      final helpRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 12,
            'method': 'tools/call',
            'params': {
              'name': 'ask_partner_for_help',
              'arguments': {
                'instanceId': newInstanceId,
                'targetPartner': 'Bob',
                'reason': 'custom',
                'note': 'Can you grab milk?',
              },
            },
          },
        ),
        helpRes,
        db: db,
        messaging: messaging,
        originOverride: origin,
        now: fixedNow,
      );
      expect(helpRes.responseData['result']['isError'], isFalse);
      final reqId = helpRes.responseData['result']['structuredContent']
          ['request']['id'] as String;

      final listHelpRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $bobPat'},
          body: {
            'jsonrpc': '2.0',
            'id': 121,
            'method': 'tools/call',
            'params': {
              'name': 'list_help_requests',
              'arguments': {'direction': 'incoming'},
            },
          },
        ),
        listHelpRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(
        listHelpRes.responseData['result']['structuredContent']['incoming'],
        hasLength(1),
      );

      final respondRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $bobPat'},
          body: {
            'jsonrpc': '2.0',
            'id': 122,
            'method': 'tools/call',
            'params': {
              'name': 'respond_partner_help',
              'arguments': {'requestId': reqId, 'action': 'accept'},
            },
          },
        ),
        respondRes,
        db: db,
        messaging: messaging,
        originOverride: origin,
        now: fixedNow,
      );
      expect(respondRes.responseData['result']['isError'], isFalse);

      // set_day_block_override defaults to merge (preserves Sleep/Work/Fun!) and fun defaults to soft
      final blockRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 13,
            'method': 'tools/call',
            'params': {
              'name': 'set_day_block_override',
              'arguments': {
                'date': '2026-12-28',
                'blocks': [
                  {
                    'label': 'Dentist',
                    'category': 'custom',
                    'startMinute': 14 * 60,
                    'endMinute': 15 * 60,
                  },
                  {
                    'label': 'Board Games',
                    'category': 'fun',
                    'startMinute': 18 * 60,
                    'endMinute': 19 * 60,
                  },
                ],
              },
            },
          },
        ),
        blockRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      expect(blockRes.responseData['result']['isError'], isFalse);
      final savedBlocks = blockRes.responseData['result']['structuredContent']
          ['blocks'] as List;
      // 3 recurring (Sleep, Work, Fun) + 2 newly merged = 5
      expect(savedBlocks.length, 5);
      final boardGames =
          savedBlocks.firstWhere((b) => b['label'] == 'Board Games');
      expect(boardGames['protection'], 'soft');

      // get_time_blocks uses user's timeZoneOffsetMinutes (UTC 02:00 with -480 -> previous local day!)
      await db.collection('users').doc('user-alice').set({
        'familyId': 'fam-1',
        'timeZoneOffsetMinutes': -480,
      });
      final tzBlocksRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 131,
            'method': 'tools/call',
            'params': {'name': 'get_time_blocks', 'arguments': const {}},
          },
        ),
        tzBlocksRes,
        db: db,
        originOverride: origin,
        now: DateTime.utc(2026, 12, 29, 2, 0),
      );
      expect(
        tzBlocksRes.responseData['result']['structuredContent']['date'],
        '2026-12-28',
      );

      // resources/read neh://week/overview (single context load) & neh://today/plan
      final weekRead = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 14,
            'method': 'resources/read',
            'params': {'uri': 'neh://week/overview'},
          },
        ),
        weekRead,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final weekDecoded = jsonDecode(
        (weekRead.responseData['result']['contents'] as List).first['text']
            as String,
      ) as Map;
      expect((weekDecoded['days'] as List).length, 7);

      // prompts/get im_running_behind
      final promptRes = TestHttpResponse();
      await handleMcpServer(
        TestHttpRequest(
          method: 'POST',
          path: '/mcp',
          headers: {'authorization': 'Bearer $pat'},
          body: {
            'jsonrpc': '2.0',
            'id': 15,
            'method': 'prompts/get',
            'params': {
              'name': 'im_running_behind',
              'arguments': {'delayMinutes': '45'},
            },
          },
        ),
        promptRes,
        db: db,
        originOverride: origin,
        now: fixedNow,
      );
      final messages = promptRes.responseData['result']['messages'] as List;
      expect(messages.first['content']['text'], contains('45 minutes behind'));
    });
  });
}
