import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mockito/mockito.dart';

import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/day_plan_provider.dart';
import 'package:nothing_ever_happens/logic/day_plan_solver.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/widgets/day_plan_banner.dart';

import '../screens/home_screen_test.mocks.dart';
import '../test_helper.dart';

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  late MockTaskRepository mockTaskRepo;

  setUp(() {
    mockTaskRepo = MockTaskRepository();
    when(mockTaskRepo.saveTaskInstance(any)).thenAnswer((_) async {});
  });

  DayPlanResult buildOverbookedPlan() {
    final puntInst = TaskInstance(
      id: 'I-punt',
      scheduleId: 'S-1',
      ruleId: 'R-1',
      title: 'Organize Closet',
      description: '',
      scheduledDate: monday,
      startRelativeTime: const RelativeTime(hour: 7, minute: 0),
      dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
    );
    final borrowInst = TaskInstance(
      id: 'I-borrow',
      scheduleId: 'S-2',
      ruleId: 'R-2',
      title: 'File Taxes',
      description: '',
      scheduledDate: monday,
      startRelativeTime: const RelativeTime(hour: 7, minute: 0),
      dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
    );
    final conflictInst = TaskInstance(
      id: 'I-conflict',
      scheduleId: 'S-3',
      ruleId: 'R-3',
      title: 'Call Bank',
      description: '',
      scheduledDate: monday,
      startRelativeTime: const RelativeTime(hour: 10, minute: 0),
      dueRelativeTime: const RelativeTime(hour: 11, minute: 0),
    );

    final proposal = DayPlanProposal(
      day: monday,
      changes: [
        DayPlanChange(
          type: DayPlanChangeType.borrowFun,
          instance: borrowInst,
          sourceDay: monday,
          proposedStartMinute: 19 * 60,
          proposedEndMinute: 20 * 60,
          borrowedBlockLabel: 'Fun & Recharge',
          borrowedMinutes: 60,
          reason: 'Borrows 60m from Fun & Recharge to fit must-do task',
        ),
        DayPlanChange(
          type: DayPlanChangeType.punt,
          instance: puntInst,
          sourceDay: monday,
          targetDay: monday.addDays(1),
          proposedStartMinute: 7 * 60,
          proposedEndMinute: 8 * 60,
          reason: 'Move to Tomorrow at 7:00 AM',
        ),
        DayPlanChange(
          type: DayPlanChangeType.overbookedConflict,
          instance: conflictInst,
          sourceDay: monday,
          reason: 'Must-do task does not fit',
        ),
      ],
    );

    return DayPlanResult(
      day: monday,
      blocks: const [],
      slots: const [],
      proposal: proposal,
      totalOpenMinutes: 300,
      usableBudgetMinutes: 255,
      completedMinutes: 0,
      plannedMinutes: 255,
      borrowedFunMinutes: 60,
    );
  }

  testWidgets(
    'confirm-first banner opens proposal sheet, dismisses without mutating, and applies selected with Undo',
    (tester) async {
      tester.view.physicalSize = const Size(500, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final plan = buildOverbookedPlan();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            dayPlanForDateProvider(monday).overrideWithValue(plan),
            taskRepositoryProvider.overrideWithValue(mockTaskRepo),
            authStateProvider.overrideWith((_) => Stream.value(null)),
          ],
          child: buildTestableWidget(
            child: const Scaffold(body: DayPlanBanner(day: monday)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Banner shows summary and Review Plan button
      expect(find.byKey(const Key('day_plan_review_banner')), findsOneWidget);
      expect(find.textContaining('1 to move'), findsOneWidget);
      expect(find.textContaining('60m Fun borrow'), findsOneWidget);
      verifyNever(mockTaskRepo.saveTaskInstance(any));

      // Open confirm-first proposal sheet
      await tester.tap(find.byKey(const Key('day_plan_review_button')));
      await tester.pumpAndSettle();

      expect(find.text('Proposed Day Plan'), findsOneWidget);
      expect(find.text('Soft-Protected Fun Borrowed'), findsOneWidget);
      expect(find.text('Move to Another Day'), findsOneWidget);
      expect(find.text('Needs Manual Adjustment'), findsOneWidget);
      expect(find.text('File Taxes'), findsOneWidget);
      expect(find.text('Organize Closet'), findsOneWidget);
      expect(find.text('Call Bank'), findsOneWidget);

      // Uncheck the punt change so only the Fun borrow is applied
      await tester.tap(find.byKey(const Key('proposal_change_punt:I-punt')));
      await tester.pumpAndSettle();
      expect(find.text('Apply Selected (1)'), findsOneWidget);

      // Confirm Apply Selected
      await tester.tap(find.byKey(const Key('day_plan_apply_button')));
      await tester.pumpAndSettle();

      final saved = verify(
        mockTaskRepo.saveTaskInstance(captureAny),
      ).captured.cast<TaskInstance>();
      expect(saved, hasLength(1));
      expect(saved.first.id, equals('I-borrow'));
      expect(saved.first.plannedStartMinute, equals(19 * 60));

      // Undo snackbar reverts the applied change
      expect(find.text('Undo'), findsOneWidget);
      reset(mockTaskRepo);
      when(mockTaskRepo.saveTaskInstance(any)).thenAnswer((_) async {});
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();

      final undone = verify(
        mockTaskRepo.saveTaskInstance(captureAny),
      ).captured.cast<TaskInstance>();
      expect(undone, hasLength(1));
      expect(undone.first.id, equals('I-borrow'));
      expect(undone.first.plannedStartMinute, isNull);
    },
  );

  testWidgets('dismissing banner hides it without mutating any tasks', (
    tester,
  ) async {
    final plan = buildOverbookedPlan();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          dayPlanForDateProvider(monday).overrideWithValue(plan),
          taskRepositoryProvider.overrideWithValue(mockTaskRepo),
          authStateProvider.overrideWith((_) => Stream.value(null)),
        ],
        child: buildTestableWidget(
          child: const Scaffold(body: DayPlanBanner(day: monday)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('day_plan_review_banner')), findsOneWidget);
    await tester.tap(find.byKey(const Key('day_plan_banner_dismiss_button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('day_plan_review_banner')), findsNothing);
    verifyNever(mockTaskRepo.saveTaskInstance(any));
  });

  testWidgets(
    'M4: renders fully localized Spanish copy in DayPlanBanner and DayPlanProposalSheet',
    (tester) async {
      tester.view.physicalSize = const Size(500, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final plan = buildOverbookedPlan();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            dayPlanForDateProvider(monday).overrideWithValue(plan),
            taskRepositoryProvider.overrideWithValue(mockTaskRepo),
            authStateProvider.overrideWith((_) => Stream.value(null)),
          ],
          child: buildTestableWidget(
            locale: const Locale('es'),
            child: const Scaffold(body: DayPlanBanner(day: monday)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Revisar plan del día'), findsOneWidget);
      expect(find.textContaining('1 para mover'), findsOneWidget);
      expect(find.textContaining('60m de diversión prestados'), findsOneWidget);

      await tester.tap(find.byKey(const Key('day_plan_review_button')));
      await tester.pumpAndSettle();

      expect(find.text('Plan diario propuesto'), findsOneWidget);
      expect(find.textContaining('Mover a Mañana'), findsOneWidget);
      expect(find.textContaining('Toma 60m prestados'), findsOneWidget);
      expect(find.textContaining('No cabe en el tiempo libre'), findsOneWidget);
    },
  );
}
