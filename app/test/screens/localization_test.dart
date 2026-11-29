import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:nothing_ever_happens/l10n/app_localizations.dart';
import 'package:nothing_ever_happens/logic/l10n_extension.dart';

void main() {
  group('AppLocalizations Strict Enforcement & Templating Tests', () {
    Widget buildTestWidget({Locale locale = const Locale('en')}) {
      return MaterialApp(
        locale: locale,
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) {
              return Column(
                children: [
                  Text(context.l10n.appName, key: const Key('app_name_text')),
                  Text(
                    context.l10n.errorOccurred,
                    key: const Key('error_occurred_text'),
                  ),
                  Text(
                    context.l10n.deleteTaskConfirmBody('TaskSchedule Alpha'),
                    key: const Key('delete_body_text'),
                  ),
                  Text(
                    context.l10n.everyNDays(3),
                    key: const Key('every_n_days_text'),
                  ),
                  Text(
                    context.l10n.everyNWeeks(4),
                    key: const Key('every_n_weeks_text'),
                  ),
                  Text(
                    context.l10n.startingDate('2026-05-29'),
                    key: const Key('starting_date_text'),
                  ),
                  Text(
                    context.l10n.onDaysOfWeek('Mon, Wed'),
                    key: const Key('on_days_text'),
                  ),
                  Text(
                    MaterialLocalizations.of(context).cancelButtonLabel,
                    key: const Key('material_cancel_text'),
                  ),
                  Text(
                    CupertinoLocalizations.of(context).todayLabel,
                    key: const Key('cupertino_today_text'),
                  ),
                ],
              );
            },
          ),
        ),
      );
    }

    testWidgets(
      'AppLocalizations loads English translations and templates correctly',
      (WidgetTester tester) async {
        await tester.pumpWidget(buildTestWidget(locale: const Locale('en')));
        await tester.pumpAndSettle();

        expect(
          tester.widget<Text>(find.byKey(const Key('app_name_text'))).data,
          'Nothing Ever Happens',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('error_occurred_text')))
              .data,
          'Error Occurred',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('delete_body_text'))).data,
          'Are you sure you want to delete "TaskSchedule Alpha"? This action will permanently remove the task.',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('every_n_days_text'))).data,
          'Every 3 days',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('every_n_weeks_text'))).data,
          'Every 4 weeks',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('starting_date_text'))).data,
          'Starting: 2026-05-29',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('on_days_text'))).data,
          'On: Mon, Wed',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('material_cancel_text')))
              .data,
          'Cancel',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('cupertino_today_text')))
              .data,
          'Today',
        );
      },
    );

    testWidgets(
      'AppLocalizations loads Spanish translations and templates correctly',
      (WidgetTester tester) async {
        await tester.pumpWidget(buildTestWidget(locale: const Locale('es')));
        await tester.pumpAndSettle();

        expect(
          tester.widget<Text>(find.byKey(const Key('app_name_text'))).data,
          'Nunca Pasa Nada',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('error_occurred_text')))
              .data,
          'Ocurrió un error',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('delete_body_text'))).data,
          '¿Estás seguro de que quieres eliminar "TaskSchedule Alpha"? Esta acción eliminará permanentemente la tarea.',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('every_n_days_text'))).data,
          'Cada 3 días',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('every_n_weeks_text'))).data,
          'Cada 4 semanas',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('starting_date_text'))).data,
          'Comenzando: 2026-05-29',
        );
        expect(
          tester.widget<Text>(find.byKey(const Key('on_days_text'))).data,
          'En: Mon, Wed',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('material_cancel_text')))
              .data,
          'Cancelar',
        );
        expect(
          tester
              .widget<Text>(find.byKey(const Key('cupertino_today_text')))
              .data,
          'Hoy',
        );
      },
    );

    testWidgets(
      'Strict enforcement throws an exception when localizations are absent',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  // Accessing context.l10n should throw a null assertion/type error
                  // because localizations are not provided in this tree.
                  final _ = context.l10n.appName;
                  return const Text('Should not render');
                },
              ),
            ),
          ),
        );

        // Verify that building the widget threw an assertion or type error
        expect(tester.takeException(), isNotNull);
      },
    );
  });
}
