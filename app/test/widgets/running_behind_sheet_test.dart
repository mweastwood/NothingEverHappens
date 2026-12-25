import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mockito/mockito.dart';

import 'package:nothing_ever_happens/logic/app_clock.dart';
import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/family_repository.dart';
import 'package:nothing_ever_happens/logic/notification_action_handler.dart';
import 'package:nothing_ever_happens/logic/notification_service.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';
import 'package:nothing_ever_happens/logic/user_settings_repository.dart';
import 'package:nothing_ever_happens/screens/home_screen.dart';
import 'package:nothing_ever_happens/widgets/running_behind_sheet.dart';

import '../screens/home_screen_test.mocks.dart';
import '../test_helper.dart';

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  UserSettings blockSettings() => const UserSettings(
    hoursAvailable: 8.0,
    planningBufferRatio: 0.0,
    timeBlocks: [
      DailyTimeBlock(
        id: 'sleep',
        label: 'Sleep',
        category: TimeBlockCategory.sleep,
        startMinute: 22 * 60,
        endMinute: 7 * 60,
      ),
      DailyTimeBlock(
        id: 'work',
        label: 'Work',
        category: TimeBlockCategory.work,
        daysOfWeek: DailyTimeBlock.weekdays,
        startMinute: 9 * 60,
        endMinute: 17 * 60,
      ),
      DailyTimeBlock(
        id: 'fun',
        label: 'Fun & Recharge',
        category: TimeBlockCategory.fun,
        startMinute: 19 * 60,
        endMinute: 21 * 60,
      ),
    ],
  );

  group('RunningBehindSheet', () {
    late MockTaskRepository mockRepo;
    late LoggingNotificationService notifService;

    setUp(() {
      AppClock.setMockTime(DateTime(2026, 12, 28, 7, 30));
      mockRepo = MockTaskRepository();
      notifService = LoggingNotificationService();
      when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
    });

    tearDown(AppClock.reset);

    testWidgets(
      'confirm-first preview switches presets, applies selected shifts/punts, resyncs reminders, and supports Undo',
      (tester) async {
        final schedShift = TaskSchedule(
          id: 'S-shift',
          title: 'Morning Laundry',
          description: '',
          estimatedDuration: const Duration(minutes: 30),
          overbookPolicy: OverbookPolicy.punt,
          schedules: [
            OneOffSchedule(
              id: 'R-shift',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 7, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
              notificationRelativeTimes: const [
                RelativeTime(hour: 7, minute: 0),
              ],
            ),
          ],
        );
        final schedSkip = TaskSchedule(
          id: 'S-skip',
          title: 'Wipe Counters',
          description: '',
          estimatedDuration: const Duration(minutes: 30),
          overbookPolicy: OverbookPolicy.skip,
          schedules: [
            OneOffSchedule(
              id: 'R-skip',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 7, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
            ),
          ],
        );

        final instShift = TaskInstance(
          id: 'I-shift',
          scheduleId: 'S-shift',
          ruleId: 'R-shift',
          title: 'Morning Laundry',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 7, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );
        final instSkip = TaskInstance(
          id: 'I-skip',
          scheduleId: 'S-skip',
          ruleId: 'R-skip',
          title: 'Wipe Counters',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 7, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              taskRepositoryProvider.overrideWithValue(mockRepo),
              notificationServiceProvider.overrideWithValue(notifService),
              userSettingsProvider.overrideWithValue(
                AsyncValue.data(blockSettings()),
              ),
              taskSchedulesProvider.overrideWithValue(
                AsyncValue.data([schedShift, schedSkip]),
              ),
              taskInstancesProvider.overrideWithValue(
                AsyncValue.data([instShift, instSkip]),
              ),
              authStateProvider.overrideWithValue(const AsyncValue.data(null)),
            ],
            child: l10nMaterialAppWrapper()(
              Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: ElevatedButton(
                      onPressed: () => RunningBehindSheet.show(
                        context,
                        sourceTaskTitle: 'Morning Laundry',
                      ),
                      child: const Text('Open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        // Confirm-first: zero mutations on open.
        verifyNever(mockRepo.saveTaskInstance(any));
        expect(find.text("I'm Running Behind"), findsOneWidget);
        expect(find.text('Triggered from: Morning Laundry'), findsOneWidget);

        // Default +30 min preset shifts both tasks from 7:00/7:30 -> 8:00/8:30.
        expect(find.text('Shifted Later Today'), findsOneWidget);
        expect(find.text('Apply Selected (2)'), findsOneWidget);

        // Switch to Low Energy -> punts Morning Laundry and skips Wipe Counters!
        await tester.tap(
          find.byKey(const Key('running_behind_preset_low_energy')),
        );
        await tester.pumpAndSettle();
        verifyNever(mockRepo.saveTaskInstance(any));
        expect(find.text('Move to Another Day'), findsOneWidget);
        expect(find.text('Skip Today (Routines)'), findsOneWidget);

        // Apply selected changes.
        await tester.tap(find.byKey(const Key('running_behind_apply_button')));
        await tester.pumpAndSettle();

        final saved = verify(
          mockRepo.saveTaskInstance(captureAny),
        ).captured.cast<TaskInstance>();
        expect(saved, hasLength(2));
        expect(
          saved.any(
            (i) => i.id == 'I-shift' && i.scheduledDate == monday.addDays(1),
          ),
          isTrue,
        );
        expect(
          saved.any((i) => i.id == 'I-skip' && i.status == TaskStatus.skipped),
          isTrue,
        );
        expect(notifService.scheduledTasks.containsKey('S-shift'), isTrue);

        // Tap Undo on SnackBar -> restores both instances and resyncs reminders!
        reset(mockRepo);
        when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
        notifService.clear();

        await tester.tap(find.text('Undo'));
        await tester.pumpAndSettle();

        final restored = verify(
          mockRepo.saveTaskInstance(captureAny),
        ).captured.cast<TaskInstance>();
        expect(restored, hasLength(2));
        expect(
          restored.any((i) => i.id == 'I-shift' && i.scheduledDate == monday),
          isTrue,
        );
        expect(
          restored.any(
            (i) => i.id == 'I-skip' && i.status == TaskStatus.pending,
          ),
          isTrue,
        );
        expect(notifService.scheduledTasks.containsKey('S-shift'), isTrue);
      },
    );

    testWidgets('unchecking a proposed change excludes it when applying', (
      tester,
    ) async {
      final schedShift = TaskSchedule(
        id: 'S-shift',
        title: 'Morning Laundry',
        description: '',
        estimatedDuration: const Duration(minutes: 30),
        overbookPolicy: OverbookPolicy.punt,
        schedules: [
          OneOffSchedule(
            id: 'R-shift',
            date: monday,
            startRelativeTime: const RelativeTime(hour: 7, minute: 0),
            dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
          ),
        ],
      );
      final schedSkip = TaskSchedule(
        id: 'S-skip',
        title: 'Wipe Counters',
        description: '',
        estimatedDuration: const Duration(minutes: 30),
        overbookPolicy: OverbookPolicy.skip,
        schedules: [
          OneOffSchedule(
            id: 'R-skip',
            date: monday,
            startRelativeTime: const RelativeTime(hour: 7, minute: 0),
            dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
          ),
        ],
      );
      final instShift = TaskInstance(
        id: 'I-shift',
        scheduleId: 'S-shift',
        ruleId: 'R-shift',
        title: 'Morning Laundry',
        description: '',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 7, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
      );
      final instSkip = TaskInstance(
        id: 'I-skip',
        scheduleId: 'S-skip',
        ruleId: 'R-skip',
        title: 'Wipe Counters',
        description: '',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 7, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRepositoryProvider.overrideWithValue(mockRepo),
            notificationServiceProvider.overrideWithValue(notifService),
            userSettingsProvider.overrideWithValue(
              AsyncValue.data(blockSettings()),
            ),
            taskSchedulesProvider.overrideWithValue(
              AsyncValue.data([schedShift, schedSkip]),
            ),
            taskInstancesProvider.overrideWithValue(
              AsyncValue.data([instShift, instSkip]),
            ),
            authStateProvider.overrideWithValue(const AsyncValue.data(null)),
          ],
          child: l10nMaterialAppWrapper()(
            Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: ElevatedButton(
                    onPressed: () => RunningBehindSheet.show(context),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const Key('running_behind_preset_low_energy')),
      );
      await tester.pumpAndSettle();

      // Deselect Wipe Counters skip, leaving only Morning Laundry punt.
      await tester.tap(
        find.byKey(const Key('running_behind_change_skip:I-skip')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Apply Selected (1)'), findsOneWidget);

      await tester.tap(find.byKey(const Key('running_behind_apply_button')));
      await tester.pumpAndSettle();

      final saved = verify(
        mockRepo.saveTaskInstance(captureAny),
      ).captured.cast<TaskInstance>();
      expect(saved, hasLength(1));
      expect(saved.single.id, equals('I-shift'));
    });

    testWidgets(
      'HomeScreen opens RunningBehindSheet on cold launch from notification action',
      (tester) async {
        final mockAuth = MockAuthRepository();
        final mockSettingsRepo = MockUserSettingsRepository();
        when(mockRepo.getTasks()).thenAnswer((_) => Stream.value(const []));
        when(mockRepo.getInstances()).thenAnswer((_) => Stream.value(const []));
        when(
          mockSettingsRepo.getSettings(),
        ).thenAnswer((_) => Stream.value(blockSettings()));

        notifService.launchNotificationResponse = NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          actionId: NotificationActionIds.runningBehind,
          payload: const NotificationActionPayload(
            scheduleId: 'S-1',
            title: 'Unload Dishwasher',
            scheduledDate: monday,
          ).toJsonString(),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authRepositoryProvider.overrideWithValue(mockAuth),
              taskRepositoryProvider.overrideWithValue(mockRepo),
              userSettingsRepositoryProvider.overrideWithValue(
                mockSettingsRepo,
              ),
              familyRepositoryProvider.overrideWithValue(null),
              notificationServiceProvider.overrideWithValue(notifService),
              authStateProvider.overrideWithValue(const AsyncValue.data(null)),
            ],
            child: l10nMaterialAppWrapper()(const HomeScreen()),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text("I'm Running Behind"), findsOneWidget);
        expect(find.text('Triggered from: Unload Dishwasher'), findsOneWidget);
      },
    );

    testWidgets(
      'HomeScreen opens RunningBehindSheet when pendingRunningBehindPromptProvider triggers live',
      (tester) async {
        final mockAuth = MockAuthRepository();
        final mockSettingsRepo = MockUserSettingsRepository();
        when(mockRepo.getTasks()).thenAnswer((_) => Stream.value(const []));
        when(mockRepo.getInstances()).thenAnswer((_) => Stream.value(const []));
        when(
          mockSettingsRepo.getSettings(),
        ).thenAnswer((_) => Stream.value(blockSettings()));

        final container = ProviderContainer(
          overrides: [
            authRepositoryProvider.overrideWithValue(mockAuth),
            taskRepositoryProvider.overrideWithValue(mockRepo),
            userSettingsRepositoryProvider.overrideWithValue(mockSettingsRepo),
            familyRepositoryProvider.overrideWithValue(null),
            notificationServiceProvider.overrideWithValue(notifService),
            authStateProvider.overrideWithValue(const AsyncValue.data(null)),
          ],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: l10nMaterialAppWrapper()(const HomeScreen()),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text("I'm Running Behind"), findsNothing);

        container
            .read(pendingRunningBehindPromptProvider.notifier)
            .trigger(
              RunningBehindTrigger(
                initialDelayMinutes: 30,
                sourceTaskTitle: 'Cook Dinner',
                triggeredAt: DateTime(2026, 12, 28, 17, 0),
              ),
            );
        await tester.pumpAndSettle();

        expect(find.text("I'm Running Behind"), findsOneWidget);
        expect(find.text('Triggered from: Cook Dinner'), findsOneWidget);
      },
    );

    testWidgets(
      'B3 & M5: +1 hour preset updates preview and late-night 23:58 Busy until opens time picker without ArgumentError',
      (tester) async {
        AppClock.setMockTime(DateTime(2026, 12, 28, 23, 58));

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              taskRepositoryProvider.overrideWithValue(mockRepo),
              notificationServiceProvider.overrideWithValue(notifService),
              userSettingsProvider.overrideWithValue(
                AsyncValue.data(blockSettings()),
              ),
              taskSchedulesProvider.overrideWithValue(
                const AsyncValue.data([]),
              ),
              taskInstancesProvider.overrideWithValue(
                const AsyncValue.data([]),
              ),
              authStateProvider.overrideWithValue(const AsyncValue.data(null)),
            ],
            child: l10nMaterialAppWrapper()(
              Scaffold(
                body: Builder(
                  builder: (context) => Center(
                    child: ElevatedButton(
                      onPressed: () => RunningBehindSheet.show(context),
                      child: const Text('Open'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        // Switch to +1 hour preset
        await tester.tap(find.byKey(const Key('running_behind_preset_plus60')));
        await tester.pumpAndSettle();
        expect(find.text('Everything still fits'), findsOneWidget);

        // Tap Busy until at 23:58 -> must NOT throw ArgumentError and opens TimePicker!
        await tester.tap(
          find.byKey(const Key('running_behind_preset_busy_until')),
        );
        await tester.pumpAndSettle();
        expect(find.byType(TimePickerDialog), findsOneWidget);

        // Confirm picked time (23:59) -> sheet remains open with Busy until selected.
        await tester.tap(find.text('OK'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Busy until'), findsOneWidget);
      },
    );
  });
}
