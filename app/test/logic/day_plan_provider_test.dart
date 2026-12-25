import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';

import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/create_task_form_notifier.dart';
import 'package:nothing_ever_happens/logic/day_plan_provider.dart';
import 'package:nothing_ever_happens/logic/day_plan_solver.dart';
import 'package:nothing_ever_happens/logic/notification_service.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';
import 'package:nothing_ever_happens/logic/user_settings_repository.dart';

import '../screens/home_screen_test.mocks.dart';

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  group('isInstanceAttributableToUserForPlan', () {
    test('includes personal tasks and tasks assigned to current user', () {
      final personal = TaskInstance(
        id: 'I-1',
        scheduleId: 'S-1',
        ruleId: 'R-1',
        title: 'Personal',
        description: '',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
      );
      final mine = TaskInstance(
        id: 'I-2',
        scheduleId: 'S-2',
        ruleId: 'R-2',
        title: 'Assigned to me',
        description: '',
        isFamily: true,
        assignedUserId: 'uid_me',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
      );
      final partner = TaskInstance(
        id: 'I-3',
        scheduleId: 'S-3',
        ruleId: 'R-3',
        title: 'Assigned to partner',
        description: '',
        isFamily: true,
        assignedUserId: 'uid_partner',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
      );

      expect(isInstanceAttributableToUserForPlan(personal, 'uid_me'), isTrue);
      expect(isInstanceAttributableToUserForPlan(mine, 'uid_me'), isTrue);
      expect(isInstanceAttributableToUserForPlan(partner, 'uid_me'), isFalse);
    });
  });

  group('dayPlanForDateProvider', () {
    test(
      'reactively computes DayPlanResult from settings, schedules, and instances',
      () async {
        final settings = UserSettings(
          hoursAvailable: 8.0,
          planningBufferRatio: 0.0,
          timeBlocks: const [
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
              label: 'Fun',
              category: TimeBlockCategory.fun,
              startMinute: 19 * 60,
              endMinute: 21 * 60,
            ),
          ],
        );

        final schedule = TaskSchedule(
          id: 'S-laundry',
          title: 'Fold Laundry',
          description: '',
          estimatedDuration: const Duration(hours: 1),
          overbookPolicy: OverbookPolicy.punt,
          schedules: [
            OneOffSchedule(
              id: 'R-1',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 7, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
            ),
          ],
        );
        final instance = TaskInstance(
          id: 'I-laundry',
          scheduleId: schedule.id,
          ruleId: schedule.schedules.first.id,
          title: 'Fold Laundry',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 7, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );

        final container = ProviderContainer(
          overrides: [
            userSettingsProvider.overrideWithValue(AsyncValue.data(settings)),
            taskSchedulesProvider.overrideWithValue(
              AsyncValue.data([schedule]),
            ),
            taskInstancesProvider.overrideWithValue(
              AsyncValue.data([instance]),
            ),
            authStateProvider.overrideWithValue(const AsyncValue.data(null)),
          ],
        );
        addTearDown(container.dispose);

        final plan = container.read(dayPlanForDateProvider(monday));
        expect(plan.slots, hasLength(1));
        expect(plan.slots.first.startMinute, equals(7 * 60));
        expect(plan.slots.first.endMinute, equals(8 * 60));
        expect(plan.proposal.hasMajorChanges, isFalse);
      },
    );
  });

  group('DayPlanApplier', () {
    late MockTaskRepository mockRepo;

    setUp(() {
      mockRepo = MockTaskRepository();
      when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
    });

    test(
      'applies punt, skip, and borrowFun, ignores conflicts, and supports Undo',
      () async {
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
        final skipInst = TaskInstance(
          id: 'I-skip',
          scheduleId: 'S-2',
          ruleId: 'R-2',
          title: 'Wipe Counters',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 7, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );
        final borrowInst = TaskInstance(
          id: 'I-borrow',
          scheduleId: 'S-3',
          ruleId: 'R-3',
          title: 'File Taxes',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 7, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );
        final conflictInst = TaskInstance(
          id: 'I-conflict',
          scheduleId: 'S-4',
          ruleId: 'R-4',
          title: 'Call Bank',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 10, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 11, minute: 0),
        );

        final snapshots = await DayPlanApplier.applyChanges(
          repository: mockRepo,
          userId: 'uid_1',
          now: DateTime.utc(2026, 12, 28, 8, 0),
          changes: [
            DayPlanChange(
              type: DayPlanChangeType.punt,
              instance: puntInst,
              sourceDay: monday,
              targetDay: monday.addDays(1),
              proposedStartMinute: 7 * 60,
              proposedEndMinute: 8 * 60,
              reason: 'Move to Tomorrow',
            ),
            DayPlanChange(
              type: DayPlanChangeType.skip,
              instance: skipInst,
              sourceDay: monday,
              reason: 'Skip routine',
            ),
            DayPlanChange(
              type: DayPlanChangeType.borrowFun,
              instance: borrowInst,
              sourceDay: monday,
              proposedStartMinute: 19 * 60,
              proposedEndMinute: 20 * 60,
              borrowedBlockLabel: 'Fun & Recharge',
              borrowedMinutes: 60,
              reason: 'Borrow 60m from Fun',
            ),
            DayPlanChange(
              type: DayPlanChangeType.overbookedConflict,
              instance: conflictInst,
              sourceDay: monday,
              reason: 'Conflict',
            ),
          ],
        );

        expect(snapshots, hasLength(3));
        final saved = verify(
          mockRepo.saveTaskInstance(captureAny),
        ).captured.cast<TaskInstance>();
        expect(saved, hasLength(3));

        final savedPunt = saved[0];
        expect(savedPunt.scheduledDate, equals(monday.addDays(1)));
        expect(savedPunt.originalScheduledDate, equals(monday));
        expect(
          savedPunt.statusReason,
          equals(InstanceStatusReason.userPunted.value),
        );
        expect(savedPunt.plannedStartMinute, equals(7 * 60));

        final savedSkip = saved[1];
        expect(savedSkip.status, equals(TaskStatus.skipped));
        expect(
          savedSkip.statusReason,
          equals(InstanceStatusReason.schedulerCapacityLimit.value),
        );

        final savedBorrow = saved[2];
        expect(savedBorrow.plannedStartMinute, equals(19 * 60));
        expect(savedBorrow.plannedEndMinute, equals(20 * 60));
        expect(
          savedBorrow.statusReason,
          equals(InstanceStatusReason.userModified.value),
        );

        // Undo restores all 3 original instances
        reset(mockRepo);
        when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
        await DayPlanApplier.undoChanges(
          repository: mockRepo,
          previousSnapshots: snapshots,
          userId: 'uid_1',
          now: DateTime.utc(2026, 12, 28, 8, 5),
        );
        final restored = verify(
          mockRepo.saveTaskInstance(captureAny),
        ).captured.cast<TaskInstance>();
        expect(restored, hasLength(3));
        expect(restored[0].scheduledDate, equals(monday));
        expect(restored[1].status, equals(TaskStatus.pending));
        expect(restored[2].plannedStartMinute, isNull);
      },
    );
  });

  group('CreateTaskFormState planner policy preservation (M3)', () {
    test(
      'preserves overbookPolicy and timeFlexibility on edit and duplicate',
      () {
        final original = TaskSchedule(
          id: 'S-pol',
          title: 'Dentist',
          description: '',
          overbookPolicy: OverbookPolicy.mustDo,
          timeFlexibility: TimeFlexibility.pinned,
          schedules: [
            OneOffSchedule(
              id: 'R-1',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 14, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 15, minute: 0),
            ),
          ],
        );

        final editState = CreateTaskFormState.initial(taskToEdit: original);
        expect(editState.overbookPolicy, equals(OverbookPolicy.mustDo));
        expect(editState.timeFlexibility, equals(TimeFlexibility.pinned));

        final dupState = CreateTaskFormState.initial(taskToDuplicate: original);
        expect(dupState.overbookPolicy, equals(OverbookPolicy.mustDo));
        expect(dupState.timeFlexibility, equals(TimeFlexibility.pinned));
      },
    );
  });

  group('Phase 2: computeRunningBehindPlan & notification resync', () {
    test(
      'computeRunningBehindPlan detects shifts against baseline and handles Low Energy',
      () {
        final settings = UserSettings(
          hoursAvailable: 8.0,
          planningBufferRatio: 0.0,
          timeBlocks: const [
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
        final schedOpt = TaskSchedule(
          id: 'S-opt',
          title: 'Fold Laundry',
          description: '',
          estimatedDuration: const Duration(minutes: 30),
          overbookPolicy: OverbookPolicy.punt,
          schedules: [
            OneOffSchedule(
              id: 'R-opt',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 7, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
            ),
          ],
        );
        final instOpt = TaskInstance(
          id: 'I-opt',
          scheduleId: 'S-opt',
          ruleId: 'R-opt',
          title: 'Fold Laundry',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 7, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );

        // At 7:30 AM, +30m -> effectiveStart = 8:00 AM -> shifts 7:00 -> 8:00.
        final shifted = computeRunningBehindPlan(
          day: monday,
          nowMinuteOfDay: 7 * 60 + 30,
          delayMinutes: 30,
          instances: [instOpt],
          schedulesById: {'S-opt': schedOpt},
          settings: settings,
        );
        expect(shifted.proposal.shifts, hasLength(1));
        expect(shifted.proposal.shifts.first.previousStartMinute, equals(420));
        expect(shifted.proposal.shifts.first.proposedStartMinute, equals(480));

        // Low Energy clears optional punt task to tomorrow!
        final lowEnergy = computeRunningBehindPlan(
          day: monday,
          nowMinuteOfDay: 7 * 60 + 30,
          clearNonEssentials: true,
          instances: [instOpt],
          schedulesById: {'S-opt': schedOpt},
          settings: settings,
        );
        expect(lowEnergy.proposal.punts, hasLength(1));
        expect(
          lowEnergy.proposal.punts.first.targetDay,
          equals(monday.addDays(1)),
        );
      },
    );

    test(
      'DayPlanApplier resyncs notifications on both applyChanges and undoChanges',
      () async {
        final mockRepo = MockTaskRepository();
        when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
        final notifService = LoggingNotificationService();

        final schedule = TaskSchedule(
          id: 'S-resync',
          title: 'Dishes',
          description: '',
          schedules: [
            OneOffSchedule(
              id: 'R-resync',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 17, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
              notificationRelativeTimes: const [
                RelativeTime(hour: 17, minute: 0),
              ],
            ),
          ],
        );
        final inst = TaskInstance(
          id: 'I-resync',
          scheduleId: 'S-resync',
          ruleId: 'R-resync',
          title: 'Dishes',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 17, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        );

        final snapshots = await DayPlanApplier.applyChanges(
          repository: mockRepo,
          notificationService: notifService,
          schedulesById: {'S-resync': schedule},
          changes: [
            DayPlanChange(
              type: DayPlanChangeType.shift,
              instance: inst,
              sourceDay: monday,
              previousStartMinute: 17 * 60,
              proposedStartMinute: 18 * 60,
              proposedEndMinute: 18 * 60 + 30,
              reason: 'Shifted',
            ),
          ],
        );

        expect(notifService.scheduledTasks.containsKey('S-resync'), isTrue);

        notifService.clear();
        await DayPlanApplier.undoChanges(
          repository: mockRepo,
          previousSnapshots: snapshots,
          notificationService: notifService,
          schedulesById: {'S-resync': schedule},
        );
        expect(notifService.scheduledTasks.containsKey('S-resync'), isTrue);
      },
    );
  });
}
