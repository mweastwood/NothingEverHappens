import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mockito/mockito.dart';
import 'package:rxdart/rxdart.dart';

import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';
import 'package:nothing_ever_happens/logic/user_settings_repository.dart';
import 'package:nothing_ever_happens/widgets/calendar_day_timeline_view.dart';
import 'package:nothing_ever_happens/widgets/time_blocks_editor_sheet.dart';

import '../screens/home_screen_test.mocks.dart';
import '../test_helper.dart';

void main() {
  testWidgets(
    'TimeBlocksEditorSheet loads starter schedule and saves protected time blocks & buffer',
    (tester) async {
      final mockSettingsRepo = MockUserSettingsRepository();
      when(mockSettingsRepo.updateSettings(any)).thenAnswer((_) async {});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            userSettingsRepositoryProvider.overrideWithValue(mockSettingsRepo),
          ],
          child: buildTestableWidget(
            child: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => TimeBlocksEditorSheet.show(
                    context,
                    settings: const UserSettings(hoursAvailable: 8.0),
                  ),
                  child: const Text('Open Editor'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open Editor'));
      await tester.pumpAndSettle();

      expect(find.text('Daily Schedule Blocks'), findsOneWidget);
      await tester.tap(find.byKey(const Key('load_starter_schedule_button')));
      await tester.pumpAndSettle();

      // Starter schedule loads Sleep, Work, and soft-protected Fun & Recharge
      expect(
        find.byKey(const Key('time_block_card_block_sleep')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('time_block_card_block_work')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('time_block_card_block_fun')),
        findsOneWidget,
      );
      expect(find.text('Soft'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_time_blocks_button')));
      await tester.pumpAndSettle();

      final saved =
          verify(mockSettingsRepo.updateSettings(captureAny)).captured.single
              as UserSettings;
      expect(saved.hasConfiguredTimeBlocks, isTrue);
      expect(saved.timeBlocks, hasLength(3));
      expect(
        saved.timeBlocks!
            .firstWhere((b) => b.category == TimeBlockCategory.fun)
            .protection,
        equals(TimeBlockProtection.soft),
      );
    },
  );

  testWidgets(
    'CalendarDayTimelineView renders shaded Sleep, Work, and soft-protected Fun bands',
    (tester) async {
      final mockAuthRepo = MockAuthRepository();
      final mockTaskRepo = MockTaskRepository();
      final mockSettingsRepo = MockUserSettingsRepository();

      // 2026-12-28 is a Monday
      const monday = CivilDay(year: 2026, month: 12, day: 28);
      final settingsWithBlocks = UserSettings(
        hoursAvailable: 8.0,
        timeBlocks: DailyTimeBlock.defaultBlocks(),
      );
      final settingsSubject = BehaviorSubject<UserSettings>.seeded(
        settingsWithBlocks,
      );
      addTearDown(settingsSubject.close);

      final task = TaskInstance(
        id: 'I-1',
        scheduleId: 'S-1',
        ruleId: 'R-1',
        title: 'Quick Errand',
        description: '',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 7, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
      );
      final schedule = TaskSchedule(
        id: 'S-1',
        title: 'Quick Errand',
        description: '',
        estimatedDuration: const Duration(minutes: 30),
        schedules: [
          OneOffSchedule(
            id: 'R-1',
            date: monday,
            startRelativeTime: const RelativeTime(hour: 7, minute: 0),
            dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
          ),
        ],
      );

      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authRepositoryProvider.overrideWithValue(mockAuthRepo),
            taskRepositoryProvider.overrideWithValue(mockTaskRepo),
            userSettingsRepositoryProvider.overrideWithValue(mockSettingsRepo),
            userSettingsProvider.overrideWith((_) => settingsSubject.stream),
          ],
          child: buildTestableWidget(
            child: CalendarDayTimelineView(
              initialDay: monday,
              onBackToMonth: () {},
              instances: [task],
              schedules: [schedule],
              today: monday,
              userSettings: settingsWithBlocks,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Work (09:00-17:00), Sleep morning/night, and Fun (19:30-21:00) bands render
      expect(
        find.byKey(const Key('timeline_block_2026-12-28_block_work_540_1020')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('timeline_block_2026-12-28_block_fun_1170_1260')),
        findsOneWidget,
      );
      expect(find.text('Work'), findsAtLeastNWidgets(1));
      expect(find.text('Fun & Recharge'), findsAtLeastNWidgets(1));
      expect(find.text('Soft'), findsAtLeastNWidgets(1));
    },
  );

  testWidgets(
    'B4: TimeBlocksEditorSheet handles planningBufferRatio up to 0.50 without Slider assertion error',
    (tester) async {
      final mockSettingsRepo = MockUserSettingsRepository();
      when(mockSettingsRepo.updateSettings(any)).thenAnswer((_) async {});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            userSettingsRepositoryProvider.overrideWithValue(mockSettingsRepo),
          ],
          child: buildTestableWidget(
            child: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => TimeBlocksEditorSheet.show(
                    context,
                    settings: UserSettings(
                      hoursAvailable: 8.0,
                      timeBlocks: DailyTimeBlock.defaultBlocks(),
                      planningBufferRatio: 0.45,
                    ),
                  ),
                  child: const Text('Open High Buffer'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open High Buffer'));
      await tester.pumpAndSettle();

      expect(find.text('Breathing-room buffer: 45%'), findsOneWidget);
      final slider = tester.widget<Slider>(
        find.byKey(const Key('planning_buffer_slider')),
      );
      expect(slider.value, closeTo(0.45, 0.001));
      expect(slider.max, equals(0.50));
    },
  );
}
