import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/l10n_extension.dart';
import 'package:nothing_ever_happens/main.dart';
import 'package:nothing_ever_happens/screens/login_screen.dart';

void main() {
  testWidgets(
    'MyApp builds cleanly with DynamicColorBuilder, material_ui theme, and appLocalizationsDelegates',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateProvider.overrideWith((ref) => Stream.value(null)),
          ],
          child: const MyApp(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(MaterialApp), findsOneWidget);
      expect(find.byType(LoginScreen), findsOneWidget);

      final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(app.localizationsDelegates, equals(appLocalizationsDelegates));

      final loginContext = tester.element(find.byType(LoginScreen));
      expect(loginContext.l10n.appName, equals('Nothing Ever Happens'));
      expect(
        MaterialLocalizations.of(loginContext).cancelButtonLabel,
        'Cancel',
      );
      expect(CupertinoLocalizations.of(loginContext).todayLabel, 'Today');
    },
  );
}
