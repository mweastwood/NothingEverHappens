import 'package:core/core.dart';
import 'package:test/test.dart';

TaskSchedule _makeSchedule({
  required String id,
  String title = 'Task',
  Duration? estimatedDuration,
  TaskPriority priority = TaskPriority.medium,
  OverbookPolicy? overbookPolicy,
  TimeFlexibility? timeFlexibility,
  bool skipIfNoCapacity = false,
  List<TaskScheduleRule>? schedules,
}) {
  return TaskSchedule(
    id: id,
    title: title,
    description: '',
    estimatedDuration: estimatedDuration,
    priority: priority,
    overbookPolicy: overbookPolicy,
    timeFlexibility: timeFlexibility,
    skipIfNoCapacity: skipIfNoCapacity,
    schedules: schedules ??
        [
          OneOffSchedule(
            id: 'r_$id',
            date: const CivilDay(year: 2026, month: 12, day: 28),
            startRelativeTime: const RelativeTime(hour: 7, minute: 0),
            dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
          ),
        ],
  );
}

TaskInstance _makeInstance({
  required String id,
  required String scheduleId,
  String title = 'Task',
  required CivilDay scheduledDate,
  CivilDay? originalScheduledDate,
  RelativeTime start = const RelativeTime(hour: 7, minute: 0),
  RelativeTime due = const RelativeTime(hour: 22, minute: 0),
  TaskStatus status = TaskStatus.pending,
  String? statusReason,
  int? plannedStartMinute,
  int? plannedEndMinute,
}) {
  return TaskInstance(
    id: id,
    scheduleId: scheduleId,
    ruleId: 'r_$scheduleId',
    title: title,
    description: '',
    scheduledDate: scheduledDate,
    originalScheduledDate: originalScheduledDate,
    startRelativeTime: start,
    dueRelativeTime: due,
    status: status,
    statusReason: statusReason,
    plannedStartMinute: plannedStartMinute,
    plannedEndMinute: plannedEndMinute,
  );
}

UserSettings _standardSettings({double bufferRatio = 0.0}) {
  return UserSettings(
    hoursAvailable: 8.0,
    planningBufferRatio: bufferRatio,
    timeBlocks: const [
      // Sleep: 22:00 -> 07:00 (hard)
      DailyTimeBlock(
        id: 'sleep',
        label: 'Sleep',
        category: TimeBlockCategory.sleep,
        startMinute: 22 * 60,
        endMinute: 7 * 60,
      ),
      // Work: Mon-Fri 09:00 -> 17:00 (hard)
      DailyTimeBlock(
        id: 'work',
        label: 'Work',
        category: TimeBlockCategory.work,
        daysOfWeek: DailyTimeBlock.weekdays,
        startMinute: 9 * 60,
        endMinute: 17 * 60,
      ),
      // Fun: Daily 19:00 -> 21:00 (soft)
      DailyTimeBlock(
        id: 'fun',
        label: 'Fun & Recharge',
        category: TimeBlockCategory.fun,
        startMinute: 19 * 60,
        endMinute: 21 * 60,
      ),
    ],
  );
}

void main() {
  const solver = DayPlanSolver();
  // Monday 2026-12-28:
  // Open non-soft windows on Mon:
  //   07:00..09:00 (120 min)
  //   17:00..19:00 (120 min)
  //   21:00..22:00 (60 min)
  // Total non-soft open = 300 min (5h).
  // Soft Fun block: 19:00..21:00 (120 min).
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  group('DayPlanSolver', () {
    test(
        'places flexible tasks strictly outside hard Sleep/Work and soft Fun blocks',
        () {
      final settings = _standardSettings();
      final s1 = _makeSchedule(
        id: 's1',
        title: 'Morning Errand',
        estimatedDuration: const Duration(hours: 2),
      );
      final s2 = _makeSchedule(
        id: 's2',
        title: 'Evening Laundry',
        estimatedDuration: const Duration(hours: 2),
      );
      final s3 = _makeSchedule(
        id: 's3',
        title: 'Quick Reset',
        estimatedDuration: const Duration(hours: 1),
      );

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'i1', scheduleId: 's1', scheduledDate: monday),
          _makeInstance(id: 'i2', scheduleId: 's2', scheduledDate: monday),
          _makeInstance(id: 'i3', scheduleId: 's3', scheduledDate: monday),
        ],
        schedulesById: {'s1': s1, 's2': s2, 's3': s3},
        settings: settings,
      );

      expect(result.proposal.hasMajorChanges, isFalse);
      expect(result.slots, hasLength(3));
      // 07:00-09:00, 17:00-19:00, 21:00-22:00 — skips Work (09-17) and Fun (19-21)!
      expect(result.slots[0].startMinute, equals(7 * 60));
      expect(result.slots[0].endMinute, equals(9 * 60));
      expect(result.slots[1].startMinute, equals(17 * 60));
      expect(result.slots[1].endMinute, equals(19 * 60));
      expect(result.slots[2].startMinute, equals(21 * 60));
      expect(result.slots[2].endMinute, equals(22 * 60));
      expect(result.borrowedFunMinutes, equals(0));
    });

    test(
        'protects soft Fun block by proposing punt/skip for overbooked flexible tasks',
        () {
      final settings = _standardSettings();
      final schedules = {
        's1': _makeSchedule(
          id: 's1',
          title: 'High Priority Project',
          estimatedDuration: const Duration(hours: 5),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.punt,
        ),
        's2': _makeSchedule(
          id: 's2',
          title: 'Organize Closet',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.low,
          overbookPolicy: OverbookPolicy.punt,
        ),
        's3': _makeSchedule(
          id: 's3',
          title: 'Wipe Counters',
          estimatedDuration: const Duration(minutes: 30),
          priority: TaskPriority.low,
          overbookPolicy: OverbookPolicy.skip,
        ),
      };

      // s1 is 5h, split across windows? Actually 5h contiguous doesn't fit in
      // 2h/2h/1h chunks, so use 3 tasks filling 2h + 2h + 1h first.
      final fillSchedules = {
        'f1': _makeSchedule(
          id: 'f1',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
        ),
        'f2': _makeSchedule(
          id: 'f2',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
        ),
        'f3': _makeSchedule(
          id: 'f3',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.high,
        ),
        's2': schedules['s2']!,
        's3': schedules['s3']!,
      };

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'if1', scheduleId: 'f1', scheduledDate: monday),
          _makeInstance(id: 'if2', scheduleId: 'f2', scheduledDate: monday),
          _makeInstance(id: 'if3', scheduleId: 'f3', scheduledDate: monday),
          _makeInstance(id: 'i2', scheduleId: 's2', scheduledDate: monday),
          _makeInstance(id: 'i3', scheduleId: 's3', scheduledDate: monday),
        ],
        schedulesById: fillSchedules,
        settings: settings,
      );

      expect(result.proposal.hasMajorChanges, isTrue);
      expect(result.borrowedFunMinutes, equals(0));
      expect(result.proposal.punts, hasLength(1));
      expect(result.proposal.punts.first.instance.id, equals('i2'));
      expect(result.proposal.punts.first.targetDay, equals(monday.addDays(1)));
      expect(result.proposal.skips, hasLength(1));
      expect(result.proposal.skips.first.instance.id, equals('i3'));
    });

    test(
        'mustDo task borrows from soft-protected Fun block with explicit borrowFun proposal',
        () {
      final settings = _standardSettings();
      final schedules = {
        'f1': _makeSchedule(
          id: 'f1',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
        'f2': _makeSchedule(
          id: 'f2',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
        'f3': _makeSchedule(
          id: 'f3',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
        'deadline': _makeSchedule(
          id: 'deadline',
          title: 'File Taxes',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.medium,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
      };

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'if1', scheduleId: 'f1', scheduledDate: monday),
          _makeInstance(id: 'if2', scheduleId: 'f2', scheduledDate: monday),
          _makeInstance(id: 'if3', scheduleId: 'f3', scheduledDate: monday),
          _makeInstance(
            id: 'ideadline',
            scheduleId: 'deadline',
            scheduledDate: monday,
          ),
        ],
        schedulesById: schedules,
        settings: settings,
      );

      expect(result.proposal.hasMajorChanges, isTrue);
      expect(result.proposal.funBorrows, hasLength(1));
      final borrow = result.proposal.funBorrows.first;
      expect(borrow.instance.id, equals('ideadline'));
      expect(borrow.borrowedMinutes, equals(60));
      expect(borrow.borrowedBlockLabel, equals('Fun & Recharge'));
      expect(borrow.proposedStartMinute, equals(19 * 60));
      expect(borrow.proposedEndMinute, equals(20 * 60));
      expect(result.borrowedFunMinutes, equals(60));
    });

    test(
        'mustDo task that cannot fit even with soft Fun emits overbookedConflict',
        () {
      final settings = _standardSettings();
      // Task window is entirely inside hard Work block (09:00..17:00)
      final s = _makeSchedule(
        id: 'urgent',
        title: 'Call Bank',
        estimatedDuration: const Duration(hours: 1),
        overbookPolicy: OverbookPolicy.mustDo,
        timeFlexibility: TimeFlexibility.windowed,
      );

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(
            id: 'iurgent',
            scheduleId: 'urgent',
            scheduledDate: monday,
            start: const RelativeTime(hour: 10, minute: 0),
            due: const RelativeTime(hour: 16, minute: 0),
          ),
        ],
        schedulesById: {'urgent': s},
        settings: settings,
      );

      expect(result.proposal.conflicts, hasLength(1));
      expect(result.proposal.conflicts.first.instance.id, equals('iurgent'));
      expect(result.slots, isEmpty);
    });

    test('applies default 30-minute duration floor to unestimated tasks', () {
      // Only 75 minutes open (07:00..08:15); 3 unestimated tasks = 90 min -> 3rd must punt!
      final tightSettings = UserSettings(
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
            daysOfWeek: {DateTime.monday},
            startMinute: 8 * 60 + 15,
            endMinute: 22 * 60,
          ),
        ],
      );

      final schedules = {
        'a': _makeSchedule(id: 'a', estimatedDuration: null),
        'b': _makeSchedule(id: 'b', estimatedDuration: null),
        'c': _makeSchedule(id: 'c', estimatedDuration: null),
      };

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'ia', scheduleId: 'a', scheduledDate: monday),
          _makeInstance(id: 'ib', scheduleId: 'b', scheduledDate: monday),
          _makeInstance(id: 'ic', scheduleId: 'c', scheduledDate: monday),
        ],
        schedulesById: schedules,
        settings: tightSettings,
      );

      expect(result.slots, hasLength(2));
      expect(result.plannedMinutes, equals(60));
      expect(result.proposal.punts, hasLength(1));
      expect(result.proposal.punts.first.instance.id, equals('ic'));
    });

    test(
        'multiple punted tasks spread across future days without overbooking tomorrow',
        () {
      // Monday & Tuesday only have 60 min open; Wednesday has plenty.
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
            id: 'busy_mon_tue',
            label: 'Work',
            category: TimeBlockCategory.work,
            daysOfWeek: {DateTime.monday, DateTime.tuesday},
            startMinute: 8 * 60,
            endMinute: 22 * 60,
          ),
        ],
      );

      final schedules = {
        't1': _makeSchedule(
            id: 't1', estimatedDuration: const Duration(hours: 1)),
        't2': _makeSchedule(
            id: 't2', estimatedDuration: const Duration(hours: 1)),
        't3': _makeSchedule(
            id: 't3', estimatedDuration: const Duration(hours: 1)),
      };

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'i1', scheduleId: 't1', scheduledDate: monday),
          _makeInstance(id: 'i2', scheduleId: 't2', scheduledDate: monday),
          _makeInstance(id: 'i3', scheduleId: 't3', scheduledDate: monday),
        ],
        schedulesById: schedules,
        settings: settings,
      );

      expect(result.slots, hasLength(1));
      expect(result.proposal.punts, hasLength(2));
      // First overflow goes to Tuesday; second spills cleanly to Wednesday!
      expect(result.proposal.punts[0].targetDay, equals(monday.addDays(1)));
      expect(result.proposal.punts[1].targetDay, equals(monday.addDays(2)));
    });

    test('replanFromNow respects effectiveStartMinute + delayMinutes', () {
      final settings = _standardSettings();
      final s1 = _makeSchedule(
        id: 's1',
        estimatedDuration: const Duration(hours: 1),
        overbookPolicy: OverbookPolicy.punt,
      );
      final s2 = _makeSchedule(
        id: 's2',
        estimatedDuration: const Duration(hours: 1),
        overbookPolicy: OverbookPolicy.punt,
      );

      // Running 30 min behind at 20:30 -> effectiveStart = 21:00 -> only 60 min left before 22:00 sleep
      final result = solver.replanFromNow(
        day: monday,
        nowMinuteOfDay: 20 * 60 + 30,
        delayMinutes: 30,
        instances: [
          _makeInstance(id: 'i1', scheduleId: 's1', scheduledDate: monday),
          _makeInstance(id: 'i2', scheduleId: 's2', scheduledDate: monday),
        ],
        schedulesById: {'s1': s1, 's2': s2},
        settings: settings,
      );

      expect(result.slots, hasLength(1));
      expect(result.slots.first.startMinute, equals(21 * 60));
      expect(result.proposal.punts, hasLength(1));
    });

    test('rotates skippable chores fairly by oldest lastCompletionTime', () {
      final settings = _standardSettings();
      // Only 1 hour open by filling 4 hours first
      final schedules = {
        'big1': _makeSchedule(
          id: 'big1',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
        ),
        'big2': _makeSchedule(
          id: 'big2',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
        ),
        'recent': _makeSchedule(
          id: 'recent',
          estimatedDuration: const Duration(hours: 1),
          overbookPolicy: OverbookPolicy.skip,
        ),
        'stale': _makeSchedule(
          id: 'stale',
          estimatedDuration: const Duration(hours: 1),
          overbookPolicy: OverbookPolicy.skip,
        ),
      };

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'ib1', scheduleId: 'big1', scheduledDate: monday),
          _makeInstance(id: 'ib2', scheduleId: 'big2', scheduledDate: monday),
          _makeInstance(
              id: 'irec', scheduleId: 'recent', scheduledDate: monday),
          _makeInstance(id: 'istl', scheduleId: 'stale', scheduledDate: monday),
        ],
        schedulesById: schedules,
        settings: settings,
        lastCompletionByScheduleId: {
          'recent': DateTime.utc(2026, 12, 27),
          'stale': DateTime.utc(2026, 12, 10),
        },
      );

      // 'stale' wins the last 1h slot; 'recent' is proposed to skip!
      expect(result.slotForInstance('istl'), isNotNull);
      expect(result.proposal.skips.map((c) => c.instance.id), equals(['irec']));
    });
  });

  group('SchedulerEngine punt safety', () {
    const engine = SchedulerEngine();

    test(
        'punted fixed-calendar occurrence is not re-spawned, pruned, or prematurely skipped',
        () {
      final rule = DailySchedule(
        id: 'daily_rule',
        startDate: const CivilDay(year: 2026, month: 12, day: 25),
        interval: 1,
        startRelativeTime: const RelativeTime(hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
        missedOccurrencePolicy: const MissedOccurrencePolicy(
          policy: MissedPolicy.preferNewer,
        ),
      );
      final task = TaskSchedule(
        id: 'task_daily',
        title: 'Water Plants',
        description: '',
        schedules: [rule],
      );

      // Monday's occurrence was punted to Tuesday by the user.
      final puntedMonday = TaskInstance(
        id: 'inst_mon',
        scheduleId: task.id,
        ruleId: task.schedules.first.id,
        title: 'Water Plants',
        description: '',
        scheduledDate: const CivilDay(year: 2026, month: 12, day: 29),
        originalScheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
        startRelativeTime: const RelativeTime(hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
        status: TaskStatus.pending,
        statusReason: InstanceStatusReason.userPunted.value,
      );
      final tuesdayRegular = TaskInstance(
        id: 'inst_tue',
        scheduleId: task.id,
        ruleId: task.schedules.first.id,
        title: 'Water Plants',
        description: '',
        scheduledDate: const CivilDay(year: 2026, month: 12, day: 29),
        startRelativeTime: const RelativeTime(hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
        status: TaskStatus.pending,
      );

      final action = engine.evaluate(
        task,
        [puntedMonday, tuesdayRegular],
        DateTime(2026, 12, 28, 18, 0),
        futureInstancesCount: 1,
        userSettings: _standardSettings(),
      );

      // Must NOT re-spawn Monday, must NOT delete or skip puntedMonday!
      expect(action.instancesToSpawn, isEmpty);
      expect(action.instancesToDelete, isEmpty);
      expect(
        action.instancesToUpdate.where((i) => i.id == 'inst_mon'),
        isEmpty,
      );
    });

    test('punted one-off occurrence is not re-spawned on its original date',
        () {
      final task = _makeSchedule(id: 'S-oneoff_1', title: 'Renew Passport');
      final puntedOneOff = TaskInstance(
        id: 'inst_oneoff',
        scheduleId: task.id,
        ruleId: task.schedules.first.id,
        title: 'Renew Passport',
        description: '',
        scheduledDate: const CivilDay(year: 2026, month: 12, day: 30),
        originalScheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
        startRelativeTime: const RelativeTime(hour: 7, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 22, minute: 0),
        status: TaskStatus.pending,
        statusReason: InstanceStatusReason.userPunted.value,
      );

      final action = engine.evaluate(
        task,
        [puntedOneOff],
        DateTime(2026, 12, 28, 12, 0),
        userSettings: _standardSettings(),
      );

      expect(action.instancesToSpawn, isEmpty);
      expect(action.instancesToDelete, isEmpty);
    });

    test(
      'B1: punted preferNewer occurrence stays pending on its punt target day and expires only on later days',
      () {
        final rule = DailySchedule(
          id: 'daily_rule',
          startDate: const CivilDay(year: 2026, month: 12, day: 25),
          interval: 1,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          missedOccurrencePolicy: const MissedOccurrencePolicy(
            policy: MissedPolicy.preferNewer,
          ),
        );
        final task = TaskSchedule(
          id: 'S-daily-pn',
          title: 'Stretch',
          description: '',
          schedules: [rule],
        );

        final puntedMonToTue = TaskInstance(
          id: 'inst_mon',
          scheduleId: task.id,
          ruleId: task.schedules.first.id,
          title: 'Stretch',
          description: '',
          scheduledDate: const CivilDay(year: 2026, month: 12, day: 29),
          originalScheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.pending,
          statusReason: InstanceStatusReason.userPunted.value,
        );
        final tueRegular = TaskInstance(
          id: 'inst_tue',
          scheduleId: task.id,
          ruleId: task.schedules.first.id,
          title: 'Stretch',
          description: '',
          scheduledDate: const CivilDay(year: 2026, month: 12, day: 29),
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.pending,
        );

        // On Tuesday (punt target day), punted Monday must NOT be auto-skipped!
        final tueAction = engine.evaluate(
          task,
          [puntedMonToTue, tueRegular],
          DateTime(2026, 12, 29, 10, 0),
          futureInstancesCount: 1,
          userSettings: _standardSettings(),
        );
        expect(
          tueAction.instancesToUpdate.where((i) => i.id == 'inst_mon'),
          isEmpty,
        );

        // On Wednesday after start time, both Tuesday-scheduled instances expire in favor of Wed
        final wedAction = engine.evaluate(
          task,
          [puntedMonToTue, tueRegular],
          DateTime(2026, 12, 30, 10, 0),
          futureInstancesCount: 1,
          userSettings: _standardSettings(),
        );
        final monUpdate = wedAction.instancesToUpdate.firstWhere(
          (i) => i.id == 'inst_mon',
        );
        expect(monUpdate.status, equals(TaskStatus.skipped));
      },
    );

    test(
      'B1: punted preferOlder occurrence to Wednesday does not skip Tuesday regular occurrence',
      () {
        final rule = DailySchedule(
          id: 'daily_po',
          startDate: const CivilDay(year: 2026, month: 12, day: 28),
          interval: 1,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          missedOccurrencePolicy: const MissedOccurrencePolicy(
            policy: MissedPolicy.preferOlder,
          ),
        );
        final task = TaskSchedule(
          id: 'S-daily-po',
          title: 'Journal',
          description: '',
          schedules: [rule],
        );

        final puntedMonToWed = TaskInstance(
          id: 'inst_mon',
          scheduleId: task.id,
          ruleId: task.schedules.first.id,
          title: 'Journal',
          description: '',
          scheduledDate: const CivilDay(year: 2026, month: 12, day: 30),
          originalScheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.pending,
          statusReason: InstanceStatusReason.userPunted.value,
        );
        final tueRegular = TaskInstance(
          id: 'inst_tue',
          scheduleId: task.id,
          ruleId: task.schedules.first.id,
          title: 'Journal',
          description: '',
          scheduledDate: const CivilDay(year: 2026, month: 12, day: 29),
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.pending,
        );

        // On Tuesday morning, Tuesday's regular occurrence must remain pending!
        final action = engine.evaluate(
          task,
          [puntedMonToWed, tueRegular],
          DateTime(2026, 12, 29, 10, 0),
          futureInstancesCount: 1,
          userSettings: _standardSettings(),
        );
        expect(
          action.instancesToUpdate.where((i) => i.id == 'inst_tue'),
          isEmpty,
        );
        expect(
          action.instancesToUpdate.where((i) => i.id == 'inst_mon'),
          isEmpty,
        );
      },
    );

    test(
      'B3: getNextOccurrenceToSpawn and getNextOccurrenceIdToDelete respect punted instances',
      () {
        final rule = DailySchedule(
          id: 'daily_proj',
          startDate: const CivilDay(year: 2026, month: 12, day: 28),
          interval: 1,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
        );
        final task = TaskSchedule(
          id: 'S-daily-proj',
          title: 'Take Vitamins',
          description: '',
          schedules: [rule],
        );

        final puntedMonToWed = TaskInstance(
          id: 'inst_mon',
          scheduleId: task.id,
          ruleId: task.schedules.first.id,
          title: 'Take Vitamins',
          description: '',
          scheduledDate: const CivilDay(year: 2026, month: 12, day: 30),
          originalScheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.pending,
          statusReason: InstanceStatusReason.userPunted.value,
        );
        final tueCompleted = TaskInstance(
          id: 'inst_tue',
          scheduleId: task.id,
          ruleId: task.schedules.first.id,
          title: 'Take Vitamins',
          description: '',
          scheduledDate: const CivilDay(year: 2026, month: 12, day: 29),
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.completed,
        );

        // Completing Tuesday must spawn Wednesday (Dec 30), NOT Thursday!
        final spawned = engine.getNextOccurrenceToSpawn(
          task,
          tueCompleted,
          DateTime(2026, 12, 29, 12, 0),
          [puntedMonToWed, tueCompleted],
        );
        expect(spawned, isNotNull);
        expect(
          spawned!.scheduledDate,
          equals(const CivilDay(year: 2026, month: 12, day: 30)),
        );

        // Undoing Tuesday must NEVER delete puntedMonToWed!
        final deleteIdWithoutWed = engine.getNextOccurrenceIdToDelete(
          task,
          tueCompleted,
          DateTime(2026, 12, 29, 12, 0),
          [puntedMonToWed, tueCompleted],
        );
        expect(deleteIdWithoutWed, isNull);
      },
    );

    test(
      'M7: SchedulerCapacityFilter bypasses auto-skip on dates with dailyBlockOverrides',
      () {
        final task = TaskSchedule(
          id: 'S-cap-override',
          title: 'Vacuum',
          description: '',
          estimatedDuration: const Duration(hours: 2),
          skipIfNoCapacity: true,
          schedules: [
            OneOffSchedule(
              id: 'r1',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 8, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
            ),
          ],
        );
        final settings = UserSettings(
          hoursAvailable: 0.5,
          dailyBlockOverrides: {
            monday.toIso8601String(): const [
              DailyTimeBlock(
                id: 'sleep',
                label: 'Sleep',
                category: TimeBlockCategory.sleep,
                startMinute: 22 * 60,
                endMinute: 6 * 60,
              ),
            ],
          },
        );

        final action = engine.evaluate(
          task,
          const [],
          DateTime(2026, 12, 28, 7, 0),
          userSettings: settings,
        );
        expect(action.instancesToSpawn, hasLength(1));
        expect(
            action.instancesToSpawn.first.status, equals(TaskStatus.pending));
      },
    );
  });

  group('Phase 1 edge cases & serialization (M1, M2, M8, N5)', () {
    test(
        'M1: DayPlanSolver respects Away (0m) dailyCapacityOverrides on today and future days',
        () {
      final settings = _standardSettings().copyWith(
        dailyCapacityOverrides: {
          monday.addDays(1).toIso8601String(): 0.0, // Tuesday Away (0m)
        },
      );
      final schedules = {
        'f1': _makeSchedule(
          id: 'S-f1',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
        ),
        'f2': _makeSchedule(
          id: 'S-f2',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
        ),
        'f3': _makeSchedule(
          id: 'S-f3',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.high,
        ),
        'overflow': _makeSchedule(
          id: 'S-ov',
          estimatedDuration: const Duration(hours: 1),
          overbookPolicy: OverbookPolicy.punt,
        ),
      };

      final result = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'i1', scheduleId: 'f1', scheduledDate: monday),
          _makeInstance(id: 'i2', scheduleId: 'f2', scheduledDate: monday),
          _makeInstance(id: 'i3', scheduleId: 'f3', scheduledDate: monday),
          _makeInstance(
              id: 'iov', scheduleId: 'overflow', scheduledDate: monday),
        ],
        schedulesById: schedules,
        settings: settings,
      );

      // Must skip Tuesday (Away 0m) and punt cleanly to Wednesday!
      expect(result.proposal.punts, hasLength(1));
      expect(result.proposal.punts.first.targetDay, equals(monday.addDays(2)));
    });

    test(
        'M2: replanFromNow does not double-subtract prior completedMinutes from freeMinutes',
        () {
      final settings = _standardSettings();
      final doneSched = _makeSchedule(
        id: 'S-done',
        estimatedDuration: const Duration(minutes: 90),
      );
      final pendingSched = _makeSchedule(
        id: 'S-pend',
        estimatedDuration: const Duration(minutes: 30),
      );

      // At 21:00 there are 60m left before 22:00 Sleep; 30m pending -> 30m free, NOT overbooked!
      final result = solver.replanFromNow(
        day: monday,
        nowMinuteOfDay: 21 * 60,
        instances: [
          _makeInstance(
            id: 'idone',
            scheduleId: 'S-done',
            scheduledDate: monday,
            status: TaskStatus.completed,
          ),
          _makeInstance(
            id: 'ipend',
            scheduleId: 'S-pend',
            scheduledDate: monday,
          ),
        ],
        schedulesById: {'S-done': doneSched, 'S-pend': pendingSched},
        settings: settings,
      );

      expect(result.usableBudgetMinutes, equals(60));
      expect(result.completedMinutes, equals(90));
      expect(result.plannedMinutes, equals(30));
      expect(result.freeMinutes, equals(30));
      expect(result.isOverbooked, isFalse);
    });

    test(
        'M8: TaskSchedule.effectiveTimeFlexibility matches DayPlanSolver when start == due',
        () {
      final pointTask = TaskSchedule(
        id: 'S-point',
        title: 'Take Medicine',
        description: '',
        estimatedDuration: const Duration(minutes: 10),
        schedules: [
          OneOffSchedule(
            id: 'r1',
            date: monday,
            startRelativeTime: const RelativeTime(hour: 8, minute: 0),
            dueRelativeTime: const RelativeTime(hour: 8, minute: 0),
          ),
        ],
      );
      final inst = _makeInstance(
        id: 'ip',
        scheduleId: pointTask.id,
        scheduledDate: monday,
        start: const RelativeTime(hour: 8, minute: 0),
        due: const RelativeTime(hour: 8, minute: 0),
      );

      expect(
          pointTask.effectiveTimeFlexibility, equals(TimeFlexibility.pinned));
      expect(
        DayPlanSolver.effectiveTimeFlexibility(inst, pointTask, 10),
        equals(TimeFlexibility.pinned),
      );
    });

    test(
        'N5: borrowFun stops re-prompting once confirmed and re-prompts if slot moves',
        () {
      final settings = _standardSettings();
      final schedules = {
        'f1': _makeSchedule(
          id: 'S-f1',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
        'f2': _makeSchedule(
          id: 'S-f2',
          estimatedDuration: const Duration(hours: 2),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
        'f3': _makeSchedule(
          id: 'S-f3',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.high,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
        'dl': _makeSchedule(
          id: 'S-dl',
          estimatedDuration: const Duration(hours: 1),
          priority: TaskPriority.medium,
          overbookPolicy: OverbookPolicy.mustDo,
        ),
      };

      // Confirmed at 19:00..20:00 -> should NOT re-prompt
      final confirmedResult = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'if1', scheduleId: 'f1', scheduledDate: monday),
          _makeInstance(id: 'if2', scheduleId: 'f2', scheduledDate: monday),
          _makeInstance(id: 'if3', scheduleId: 'f3', scheduledDate: monday),
          _makeInstance(
            id: 'idl',
            scheduleId: 'dl',
            scheduledDate: monday,
            plannedStartMinute: 19 * 60,
            plannedEndMinute: 20 * 60,
            statusReason: InstanceStatusReason.userModified.value,
          ),
        ],
        schedulesById: schedules,
        settings: settings,
      );
      expect(confirmedResult.borrowedFunMinutes, equals(60));
      expect(confirmedResult.proposal.funBorrows, isEmpty);

      // If previously confirmed slot was 20:00..21:00 and that slot is now
      // occupied (forcing solver to move dl to 19:00..20:00) -> re-prompts!
      final schedPinned = _makeSchedule(
        id: 'S-pin-20',
        estimatedDuration: const Duration(hours: 1),
        timeFlexibility: TimeFlexibility.pinned,
      );
      final movedResult = solver.planDay(
        day: monday,
        instances: [
          _makeInstance(id: 'if1', scheduleId: 'f1', scheduledDate: monday),
          _makeInstance(id: 'if2', scheduleId: 'f2', scheduledDate: monday),
          _makeInstance(id: 'if3', scheduleId: 'f3', scheduledDate: monday),
          _makeInstance(
            id: 'ipin20',
            scheduleId: 'pin20',
            scheduledDate: monday,
            start: const RelativeTime(hour: 20, minute: 0),
            due: const RelativeTime(hour: 21, minute: 0),
          ),
          _makeInstance(
            id: 'idl',
            scheduleId: 'dl',
            scheduledDate: monday,
            plannedStartMinute: 20 * 60,
            plannedEndMinute: 21 * 60,
            statusReason: InstanceStatusReason.userModified.value,
          ),
        ],
        schedulesById: {...schedules, 'pin20': schedPinned},
        settings: settings,
      );
      expect(movedResult.slotForInstance('idl')!.startMinute, equals(19 * 60));
      expect(movedResult.proposal.funBorrows, hasLength(1));
    });

    test(
        'N5: TaskInstance and TaskSchedule round-trip new planner fields and handle legacy maps',
        () {
      final inst = _makeInstance(
        id: 'I-rt',
        scheduleId: 'S-rt',
        scheduledDate: monday.addDays(1),
        originalScheduledDate: monday,
        plannedStartMinute: 1020,
        plannedEndMinute: 1080,
      );
      final decodedInst = TaskInstance.fromMap({
        ...inst.toMap(),
        'id': inst.id,
      });
      expect(decodedInst.originalScheduledDate, equals(monday));
      expect(decodedInst.plannedStartMinute, equals(1020));
      expect(decodedInst.plannedEndMinute, equals(1080));

      final legacyInstMap = Map<String, dynamic>.from(inst.toMap())
        ..['id'] = 'I-leg'
        ..remove('originalScheduledDate')
        ..remove('plannedStartMinute')
        ..remove('plannedEndMinute');
      final decodedLegacyInst = TaskInstance.fromMap(legacyInstMap);
      expect(decodedLegacyInst.originalScheduledDate, isNull);
      expect(decodedLegacyInst.plannedStartMinute, isNull);
      expect(decodedLegacyInst.plannedEndMinute, isNull);

      final sched = _makeSchedule(
        id: 'S-rt',
        overbookPolicy: OverbookPolicy.mustDo,
        timeFlexibility: TimeFlexibility.pinned,
      );
      final decodedSched = TaskSchedule.fromMap({
        ...sched.toMap(),
        'id': sched.id,
      });
      expect(decodedSched.overbookPolicy, equals(OverbookPolicy.mustDo));
      expect(decodedSched.timeFlexibility, equals(TimeFlexibility.pinned));

      final cleared = decodedSched.copyWith(
        clearOverbookPolicy: true,
        clearTimeFlexibility: true,
      );
      expect(cleared.overbookPolicy, isNull);
      expect(cleared.timeFlexibility, isNull);
    });
  });

  group('Phase 2: Running Behind & Low Energy replanning', () {
    test(
      'clearNonEssentials keeps pinned and mustDo tasks while punting punt tasks and skipping routine skip tasks',
      () {
        final settings = _standardSettings();
        final schedPinned = _makeSchedule(
          id: 'S-pin',
          title: 'Dentist',
          estimatedDuration: const Duration(hours: 1),
          timeFlexibility: TimeFlexibility.pinned,
        );
        final schedMust = _makeSchedule(
          id: 'S-must',
          title: 'Pay Rent',
          estimatedDuration: const Duration(minutes: 30),
          overbookPolicy: OverbookPolicy.mustDo,
        );
        final schedPunt = _makeSchedule(
          id: 'S-punt',
          title: 'Clean Garage',
          estimatedDuration: const Duration(hours: 1),
          overbookPolicy: OverbookPolicy.punt,
        );
        final schedSkip = _makeSchedule(
          id: 'S-skip',
          title: 'Water Plants',
          estimatedDuration: const Duration(minutes: 30),
          overbookPolicy: OverbookPolicy.skip,
        );

        final result = solver.replanFromNow(
          day: monday,
          nowMinuteOfDay: 17 * 60, // 5:00 PM
          instances: [
            _makeInstance(
              id: 'I-pin',
              scheduleId: 'S-pin',
              title: 'Dentist',
              scheduledDate: monday,
              start: const RelativeTime(hour: 17, minute: 0),
              due: const RelativeTime(hour: 18, minute: 0),
            ),
            _makeInstance(
              id: 'I-must',
              scheduleId: 'S-must',
              title: 'Pay Rent',
              scheduledDate: monday,
            ),
            _makeInstance(
              id: 'I-punt',
              scheduleId: 'S-punt',
              title: 'Clean Garage',
              scheduledDate: monday,
            ),
            _makeInstance(
              id: 'I-skip',
              scheduleId: 'S-skip',
              title: 'Water Plants',
              scheduledDate: monday,
            ),
          ],
          schedulesById: {
            'S-pin': schedPinned,
            'S-must': schedMust,
            'S-punt': schedPunt,
            'S-skip': schedSkip,
          },
          settings: settings,
          clearNonEssentials: true,
        );

        // Pinned and mustDo remain scheduled today.
        expect(result.slotForInstance('I-pin'), isNotNull);
        expect(result.slotForInstance('I-must'), isNotNull);
        expect(result.slotForInstance('I-punt'), isNull);
        expect(result.slotForInstance('I-skip'), isNull);

        expect(result.proposal.punts, hasLength(1));
        expect(result.proposal.punts.first.instance.id, equals('I-punt'));
        expect(
            result.proposal.punts.first.targetDay, equals(monday.addDays(1)));

        expect(result.proposal.skips, hasLength(1));
        expect(result.proposal.skips.first.instance.id, equals('I-skip'));
        expect(result.proposal.funBorrows, isEmpty);
      },
    );

    test(
      'replanFromNow with baselineStartMinuteByInstanceId emits shift changes for pushed tasks and omits unchanged ones',
      () {
        final settings = _standardSettings();
        final schedEarly = _makeSchedule(
          id: 'S-early',
          title: 'Morning Laundry',
          estimatedDuration: const Duration(minutes: 30),
        );
        final schedLate = _makeSchedule(
          id: 'S-late',
          title: 'Evening Prep',
          estimatedDuration: const Duration(minutes: 30),
        );

        final instances = [
          _makeInstance(
            id: 'I-early',
            scheduleId: 'S-early',
            title: 'Morning Laundry',
            scheduledDate: monday,
            start: const RelativeTime(hour: 7, minute: 0),
            due: const RelativeTime(hour: 22, minute: 0),
          ),
          _makeInstance(
            id: 'I-late',
            scheduleId: 'S-late',
            title: 'Evening Prep',
            scheduledDate: monday,
            start: const RelativeTime(hour: 17, minute: 0),
            due: const RelativeTime(hour: 22, minute: 0),
          ),
        ];
        final schedulesById = {'S-early': schedEarly, 'S-late': schedLate};

        // Full-day baseline places I-early at 7:00 and I-late at 17:00.
        final baseline = solver.planDay(
          day: monday,
          instances: instances,
          schedulesById: schedulesById,
          settings: settings,
        );
        final baselineStarts = {
          for (final slot in baseline.slots) slot.instance.id: slot.startMinute,
        };
        expect(baselineStarts['I-early'], equals(7 * 60));
        expect(baselineStarts['I-late'], equals(17 * 60));

        // At 7:30 AM, user taps "+30 min" -> effectiveStart = 8:00 AM.
        // I-early shifts 7:00 -> 8:00; I-late stays at 17:00 (no shift!).
        final replanned = solver.replanFromNow(
          day: monday,
          nowMinuteOfDay: 7 * 60 + 30,
          delayMinutes: 30,
          instances: instances,
          schedulesById: schedulesById,
          settings: settings,
          baselineStartMinuteByInstanceId: baselineStarts,
        );

        expect(replanned.proposal.hasAnyChanges, isTrue);
        expect(replanned.proposal.hasMajorChanges, isFalse);
        expect(replanned.proposal.shifts, hasLength(1));
        final shift = replanned.proposal.shifts.first;
        expect(shift.instance.id, equals('I-early'));
        expect(shift.previousStartMinute, equals(7 * 60));
        expect(shift.proposedStartMinute, equals(8 * 60));
        expect(shift.proposedEndMinute, equals(8 * 60 + 30));
      },
    );

    test(
      'mid-day replan with scalar capacity override counts prior completedMinutes against override budget',
      () {
        // Override Monday to 2.0h (120m) total on a block-scheduled day.
        final settings = _standardSettings().copyWith(
          dailyCapacityOverrides: {monday.toIso8601String(): 2.0},
        );
        final schedDone = _makeSchedule(
          id: 'S-done',
          estimatedDuration: const Duration(minutes: 90),
        );
        final schedPending = _makeSchedule(
          id: 'S-pending',
          estimatedDuration: const Duration(minutes: 60),
          overbookPolicy: OverbookPolicy.punt,
        );

        // User already completed 90m this morning; only 30m remain under the 2h override,
        // even though there are 120m of physical open time after 17:00!
        final result = solver.replanFromNow(
          day: monday,
          nowMinuteOfDay: 17 * 60,
          instances: [
            _makeInstance(
              id: 'I-done',
              scheduleId: 'S-done',
              scheduledDate: monday,
              status: TaskStatus.completed,
            ),
            _makeInstance(
              id: 'I-pending',
              scheduleId: 'S-pending',
              scheduledDate: monday,
            ),
          ],
          schedulesById: {'S-done': schedDone, 'S-pending': schedPending},
          settings: settings,
        );

        expect(result.completedMinutes, equals(90));
        expect(result.usableBudgetMinutes, equals(120));
        expect(result.budgetUsedMinutes, equals(90));
        expect(result.freeMinutes, equals(30));
        // 60m task exceeds the remaining 30m scalar override budget -> proposed punt!
        expect(result.slotForInstance('I-pending'), isNull);
        expect(result.proposal.punts, hasLength(1));
      },
    );

    test(
      'mid-day replan with large scalar override still respects physical remaining open time without double-counting completedMinutes',
      () {
        // Override Monday to 5.0h (300m); 90m completed earlier; 150m open left
        // (17:30..19:00 = 90m plus 21:00..22:00 = 60m).
        final settings = _standardSettings().copyWith(
          dailyCapacityOverrides: {monday.toIso8601String(): 5.0},
        );
        final schedDone = _makeSchedule(
          id: 'S-done',
          estimatedDuration: const Duration(minutes: 90),
        );
        final schedFits = _makeSchedule(
          id: 'S-fits',
          estimatedDuration: const Duration(minutes: 60),
          overbookPolicy: OverbookPolicy.punt,
        );

        final result = solver.replanFromNow(
          day: monday,
          nowMinuteOfDay: 17 * 60 + 30,
          instances: [
            _makeInstance(
              id: 'I-done',
              scheduleId: 'S-done',
              scheduledDate: monday,
              status: TaskStatus.completed,
            ),
            _makeInstance(
              id: 'I-fits',
              scheduleId: 'S-fits',
              scheduledDate: monday,
            ),
          ],
          schedulesById: {'S-done': schedDone, 'S-fits': schedFits},
          settings: settings,
        );

        // physicalCap = 90 (completed) + 150 (remaining open) = 240 < 300 -> 150m left for pending!
        expect(result.usableBudgetMinutes, equals(240));
        expect(result.slotForInstance('I-fits'), isNotNull);
        expect(
          result.slotForInstance('I-fits')!.startMinute,
          equals(17 * 60 + 30),
        );
        expect(result.freeMinutes, equals(90));
      },
    );

    test(
      'B1: preserves user-confirmed plannedStartMinute in planDay(effectiveStartMinute: 0) and never proposes backward shifts during replanFromNow',
      () {
        final settings = _standardSettings();
        final schedShifted = _makeSchedule(
          id: 'S-shifted',
          title: 'Fold Laundry',
          estimatedDuration: const Duration(minutes: 30),
        );
        final schedOther = _makeSchedule(
          id: 'S-other',
          title: 'Quick Tidy',
          estimatedDuration: const Duration(minutes: 30),
        );

        // User previously shifted Fold Laundry from 7:00 AM -> 8:00 AM (480).
        final shiftedInst = _makeInstance(
          id: 'I-shifted',
          scheduleId: 'S-shifted',
          title: 'Fold Laundry',
          scheduledDate: monday,
          start: const RelativeTime(hour: 7, minute: 0),
          due: const RelativeTime(hour: 22, minute: 0),
          plannedStartMinute: 8 * 60,
          plannedEndMinute: 8 * 60 + 30,
          statusReason: InstanceStatusReason.userModified.value,
        );
        final otherInst = _makeInstance(
          id: 'I-other',
          scheduleId: 'S-other',
          title: 'Quick Tidy',
          scheduledDate: monday,
          start: const RelativeTime(hour: 7, minute: 0),
          due: const RelativeTime(hour: 22, minute: 0),
        );

        // 1. Full-day planDay (used by Calendar Timeline) must keep I-shifted at 8:00 AM!
        final fullDay = solver.planDay(
          day: monday,
          instances: [shiftedInst, otherInst],
          schedulesById: {'S-shifted': schedShifted, 'S-other': schedOther},
          settings: settings,
        );
        expect(
          fullDay.slotForInstance('I-shifted')!.startMinute,
          equals(8 * 60),
        );
        expect(fullDay.slotForInstance('I-other')!.startMinute, equals(7 * 60));
        expect(fullDay.proposal.shifts, isEmpty);

        // 2. Running Behind at 7:00 AM (+30m -> 7:30 AM) must NOT move I-shifted backward to 7:30!
        final earlyReplan = solver.replanFromNow(
          day: monday,
          nowMinuteOfDay: 7 * 60,
          delayMinutes: 30,
          instances: [shiftedInst],
          schedulesById: {'S-shifted': schedShifted},
          settings: settings,
        );
        expect(
          earlyReplan.slotForInstance('I-shifted')!.startMinute,
          equals(8 * 60),
        );
        expect(earlyReplan.proposal.shifts, isEmpty);

        // 3. Running Behind at 7:45 AM (+30m -> 8:15 AM) pushes I-shifted forward 8:00 -> 8:15!
        final lateReplan = solver.replanFromNow(
          day: monday,
          nowMinuteOfDay: 7 * 60 + 45,
          delayMinutes: 30,
          instances: [shiftedInst],
          schedulesById: {'S-shifted': schedShifted},
          settings: settings,
        );
        expect(
          lateReplan.slotForInstance('I-shifted')!.startMinute,
          equals(8 * 60 + 15),
        );
        expect(lateReplan.proposal.shifts, hasLength(1));
        expect(
          lateReplan.proposal.shifts.first.previousStartMinute,
          equals(8 * 60),
        );
        expect(
          lateReplan.proposal.shifts.first.proposedStartMinute,
          equals(8 * 60 + 15),
        );
      },
    );
  });
}
