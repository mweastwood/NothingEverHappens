import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/connected_apps_client.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/screens/connected_apps_screen.dart';

class _FakeConnectedAppsClient extends ConnectedAppsClient {
  final List<String> revokedIds = [];
  bool nextRevokeSuccess = true;
  PersonalAccessTokenResult nextPatResult = const PersonalAccessTokenResult(
    success: true,
    tokenId: 'pat_1',
    token: 'neh_pat_secret_once_12345',
    name: 'Gemini CLI',
    scopes: ['mcp:read', 'mcp:write', 'mcp:partner_help'],
  );

  _FakeConnectedAppsClient()
    : super(baseOrigin: 'https://nothing-ever-happens-prod.web.app');

  @override
  Future<PersonalAccessTokenResult> createPersonalAccessToken({
    required String name,
    required List<String> scopes,
    int expiresInDays = 90,
  }) async {
    return nextPatResult;
  }

  @override
  Future<bool> revokeSession(String tokenId) async {
    revokedIds.add(tokenId);
    return nextRevokeSuccess;
  }
}

void main() {
  testWidgets(
    'displays MCP endpoint URL, lists linked sessions & expired PAT badge, revokes session, and creates PAT',
    (tester) async {
      final fakeClient = _FakeConnectedAppsClient();
      final sessions = [
        ConnectedAppSession(
          id: 'tok_gemini_1',
          clientId: 'neh_cli_1',
          clientName: 'Google Gemini',
          grantType: 'oauth',
          scopes: const ['mcp:read', 'mcp:write'],
          createdAt: DateTime.utc(2026, 12, 25),
          lastUsedAt: DateTime.utc(2026, 12, 25),
          refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        ),
        ConnectedAppSession(
          id: 'pat_expired_1',
          clientId: 'pat',
          clientName: 'Old Script Token',
          grantType: 'pat',
          scopes: const ['mcp:read'],
          createdAt: DateTime.utc(2025, 1, 1),
          accessExpiresAt: DateTime.utc(2025, 4, 1),
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectedAppsClientProvider.overrideWithValue(fakeClient),
            connectedAppSessionsProvider.overrideWith(
              (ref) => Stream.value(sessions),
            ),
          ],
          child: const MaterialApp(home: ConnectedAppsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      // Displays MCP URL, linked session, and Expired badge on expired PAT
      expect(
        find.text('https://nothing-ever-happens-prod.web.app/mcp'),
        findsOneWidget,
      );
      expect(find.text('Google Gemini'), findsOneWidget);
      expect(find.byKey(const Key('expired_badge_tok_gemini_1')), findsNothing);
      expect(
        find.byKey(const Key('expired_badge_pat_expired_1')),
        findsOneWidget,
      );

      // Revoke session with confirmation dialog
      await tester.tap(find.byKey(const Key('revoke_session_tok_gemini_1')));
      await tester.pumpAndSettle();
      expect(find.text('Revoke Access?'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, 'Revoke'));
      await tester.pumpAndSettle();
      expect(fakeClient.revokedIds, ['tok_gemini_1']);

      // Mint Personal Access Token
      await tester.tap(find.byKey(const Key('create_pat_button')));
      await tester.pumpAndSettle();
      expect(find.text('Create Personal Access Token'), findsOneWidget);

      await tester.tap(find.byKey(const Key('create_pat_confirm_button')));
      await tester.pumpAndSettle();

      expect(find.text('Copy Your Token Now'), findsOneWidget);
      expect(find.text('neh_pat_secret_once_12345'), findsOneWidget);
    },
  );

  testWidgets(
    'shows failure snackbar cleanly when revoke fails with no Firestore fallback',
    (tester) async {
      final fakeClient = _FakeConnectedAppsClient()..nextRevokeSuccess = false;
      final sessions = [
        ConnectedAppSession(
          id: 'tok_fail_1',
          clientId: 'neh_cli_1',
          clientName: 'Failing App',
          grantType: 'oauth',
          scopes: const ['mcp:read'],
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectedAppsClientProvider.overrideWithValue(fakeClient),
            connectedAppSessionsProvider.overrideWith(
              (ref) => Stream.value(sessions),
            ),
            firestoreProvider.overrideWithValue(null),
            authStateProvider.overrideWith((ref) => Stream.value(null)),
          ],
          child: const MaterialApp(home: ConnectedAppsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('revoke_session_tok_fail_1')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Revoke'));
      await tester.pumpAndSettle();

      expect(find.text('Failed to revoke "Failing App"'), findsOneWidget);
    },
  );
}
