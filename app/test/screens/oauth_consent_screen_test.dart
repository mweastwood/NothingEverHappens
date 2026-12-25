import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/connected_apps_client.dart';
import 'package:nothing_ever_happens/main.dart';
import 'package:nothing_ever_happens/screens/oauth_consent_screen.dart';

class _FakeUser implements fb_auth.User {
  @override
  final String uid;
  @override
  final String? email;

  _FakeUser({required this.uid, this.email});

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeConnectedAppsClient extends ConnectedAppsClient {
  String? lastFetchedRequestId;
  String? lastApprovedRequestId;
  bool? lastApproved;
  OAuthRequestLookupResult nextLookupResult;
  OAuthApproveResult nextApproveResult;

  _FakeConnectedAppsClient({
    this.nextLookupResult = const OAuthRequestLookupResult(
      success: true,
      details: OAuthAuthorizationRequestDetails(
        requestId: 'neh_req_123',
        clientId: 'neh_cli_123',
        clientName: 'Google Gemini',
        redirectUri: 'https://oauth-redirect.googleusercontent.com/r/neh',
        redirectHost: 'oauth-redirect.googleusercontent.com',
        scopes: ['mcp:read', 'mcp:write'],
        state: 's1',
      ),
    ),
    this.nextApproveResult = const OAuthApproveResult(
      success: true,
      redirectUrl:
          'https://oauth-redirect.googleusercontent.com/r/neh?code=neh_code_abc&state=s1',
    ),
  }) : super(baseOrigin: 'https://nothing-ever-happens-prod.web.app');

  @override
  Future<OAuthRequestLookupResult> fetchAuthorizationRequest(
    String requestId,
  ) async {
    lastFetchedRequestId = requestId;
    return nextLookupResult;
  }

  @override
  Future<OAuthApproveResult> approveAuthorization({
    required String requestId,
    required bool approved,
  }) async {
    lastApprovedRequestId = requestId;
    lastApproved = approved;
    return nextApproveResult;
  }
}

void main() {
  final validUri = Uri.parse(
    'https://nothing-ever-happens-prod.web.app/oauth/consent?request_id=neh_req_123',
  );

  testWidgets('shows invalid request card when request_id is missing', (
    tester,
  ) async {
    final fakeClient = _FakeConnectedAppsClient();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateProvider.overrideWith((ref) => Stream.value(null)),
          connectedAppsClientProvider.overrideWithValue(fakeClient),
        ],
        child: MaterialApp(
          home: OAuthConsentScreen(consentUri: Uri.parse('/oauth/consent')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Invalid Authorization Request'), findsOneWidget);
    expect(fakeClient.lastFetchedRequestId, isNull);
  });

  testWidgets(
    'shows invalid request card when server lookup rejects expired request',
    (tester) async {
      final fakeClient = _FakeConnectedAppsClient(
        nextLookupResult: const OAuthRequestLookupResult(
          success: false,
          error: 'Authorization request has expired.',
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(null)),
            connectedAppsClientProvider.overrideWithValue(fakeClient),
          ],
          child: MaterialApp(home: OAuthConsentScreen(consentUri: validUri)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Invalid Authorization Request'), findsOneWidget);
      expect(find.text('Authorization request has expired.'), findsOneWidget);
    },
  );

  testWidgets('shows loading spinner while authStateProvider is loading', (
    tester,
  ) async {
    final fakeClient = _FakeConnectedAppsClient();
    final authController = StreamController<fb_auth.User?>();
    addTearDown(authController.close);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateProvider.overrideWith((ref) => authController.stream),
          connectedAppsClientProvider.overrideWithValue(fakeClient),
        ],
        child: MaterialApp(home: OAuthConsentScreen(consentUri: validUri)),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('oauth_consent_loading')), findsOneWidget);
    expect(find.text('Sign in with Google'), findsNothing);
  });

  testWidgets(
    'ignores spoofed URL client_name and renders server-verified metadata when signed out',
    (tester) async {
      final fakeClient = _FakeConnectedAppsClient();
      final spoofedUri = Uri.parse(
        'https://nothing-ever-happens-prod.web.app/oauth/consent'
        '?request_id=neh_req_123&client_name=Spoofed+Phish',
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(null)),
            connectedAppsClientProvider.overrideWithValue(fakeClient),
          ],
          child: MaterialApp(home: OAuthConsentScreen(consentUri: spoofedUri)),
        ),
      );
      await tester.pumpAndSettle();

      expect(fakeClient.lastFetchedRequestId, 'neh_req_123');
      expect(find.text('Sign in to connect Google Gemini'), findsOneWidget);
      expect(find.textContaining('Spoofed'), findsNothing);
      expect(
        find.byKey(const Key('oauth_consent_sign_in_button')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'approving consent sends request_id to ConnectedAppsClient and falls back gracefully on redirect exception',
    (tester) async {
      final fakeClient = _FakeConnectedAppsClient();
      var redirectAttempts = 0;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateProvider.overrideWith(
              (ref) => Stream.value(
                _FakeUser(uid: 'u1', email: 'alice@example.com'),
              ),
            ),
            connectedAppsClientProvider.overrideWithValue(fakeClient),
          ],
          child: MaterialApp(
            home: OAuthConsentScreen(
              consentUri: validUri,
              onRedirect: (url) async {
                redirectAttempts++;
                if (redirectAttempts == 1) {
                  throw Exception('Browser blocked popup');
                }
                return true;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Authorize Google Gemini?'), findsOneWidget);
      expect(find.text('Signed in as alice@example.com'), findsOneWidget);
      expect(find.text('mcp:read'), findsOneWidget);
      expect(find.text('mcp:write'), findsOneWidget);

      await tester.tap(find.byKey(const Key('oauth_consent_approve_button')));
      await tester.pumpAndSettle();

      expect(fakeClient.lastApprovedRequestId, 'neh_req_123');
      expect(fakeClient.lastApproved, isTrue);
      expect(find.text('Authorization Ready'), findsOneWidget);
      expect(
        find.byKey(const Key('oauth_consent_retry_redirect_button')),
        findsOneWidget,
      );

      // Retry redirect button works
      await tester.tap(
        find.byKey(const Key('oauth_consent_retry_redirect_button')),
      );
      await tester.pumpAndSettle();
      expect(redirectAttempts, 2);
    },
  );

  testWidgets('denying consent sends approved=false and redirects with error', (
    tester,
  ) async {
    final fakeClient = _FakeConnectedAppsClient(
      nextApproveResult: const OAuthApproveResult(
        success: true,
        redirectUrl:
            'https://oauth-redirect.googleusercontent.com/r/neh?error=access_denied&state=s1',
      ),
    );
    String? redirectedUrl;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateProvider.overrideWith(
            (ref) =>
                Stream.value(_FakeUser(uid: 'u1', email: 'alice@example.com')),
          ),
          connectedAppsClientProvider.overrideWithValue(fakeClient),
        ],
        child: MaterialApp(
          home: OAuthConsentScreen(
            consentUri: validUri,
            onRedirect: (url) async {
              redirectedUrl = url;
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('oauth_consent_deny_button')));
    await tester.pumpAndSettle();

    expect(fakeClient.lastApproved, isFalse);
    expect(redirectedUrl, contains('error=access_denied'));
  });

  testWidgets(
    'MyApp opens /oauth/consent as single root route without a Back button',
    (tester) async {
      final fakeClient = _FakeConnectedAppsClient();
      tester.platformDispatcher.defaultRouteNameTestValue =
          '/oauth/consent?request_id=neh_req_123';
      addTearDown(tester.platformDispatcher.clearDefaultRouteNameTestValue);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateProvider.overrideWith(
              (ref) => Stream.value(
                _FakeUser(uid: 'u1', email: 'alice@example.com'),
              ),
            ),
            connectedAppsClientProvider.overrideWithValue(fakeClient),
          ],
          child: const MyApp(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Authorize Google Gemini?'), findsOneWidget);
      expect(find.byType(BackButton), findsNothing);
    },
  );
}
