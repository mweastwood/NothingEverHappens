import 'package:core/core.dart';
import 'package:test/test.dart';

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  group('DayPlanTileSnapshot', () {
    test(
        'builds compact Wear Tile snapshot from DayPlanResult and round-trips JSON',
        () {
      const settings = UserSettings(
        hoursAvailable: 6.0,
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
        ],
      );

      final sched = TaskSchedule(
        id: 'S-1',
        title: 'Unload Dishwasher',
        description: '',
        estimatedDuration: const Duration(minutes: 25),
        overbookPolicy: OverbookPolicy.punt,
        schedules: [
          OneOffSchedule(
            id: 'R-1',
            date: monday,
            startRelativeTime: const RelativeTime(hour: 17, minute: 0),
            dueRelativeTime: const RelativeTime(hour: 21, minute: 0),
          ),
        ],
      );
      final inst = TaskInstance(
        id: 'I-1',
        scheduleId: 'S-1',
        ruleId: 'R-1',
        title: 'Unload Dishwasher',
        description: '',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 17, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 21, minute: 0),
        isFamily: true,
      );

      final plan = const DayPlanSolver().planDay(
        day: monday,
        instances: [inst],
        schedulesById: {'S-1': sched},
        settings: settings,
        effectiveStartMinute: 14 * 60, // Inside Work block
      );

      final incomingHelp = PartnerHelpRequest(
        id: 'HR-1',
        familyId: 'fam-1',
        instanceId: 'I-help',
        scheduleId: 'S-help',
        isFamilyTask: true,
        taskTitle: 'Pick up Milk',
        scheduledDate: monday,
        requestedByUserId: 'partner-1',
        requestedByName: 'Sarah',
        targetUserId: 'me',
        targetUserName: 'Alex',
        note: 'Stuck in traffic',
        status: PartnerHelpStatus.pending,
        createdAt: DateTime.utc(2026, 12, 28, 21, 0),
      );

      final snapshot = DayPlanTileSnapshot.fromPlan(
        plan: plan,
        generatedAt: DateTime.utc(2026, 12, 28, 22, 0),
        nowMinuteOfDay: 14 * 60,
        timezoneOffsetMinutes: -480,
        completedTodayCount: 3,
        totalPendingTodayCount: 1,
        incomingHelpRequests: [incomingHelp],
        overbookPoliciesByScheduleId: {'S-1': OverbookPolicy.punt},
        familyId: 'fam-1',
        defaultPartnerUserId: 'partner-1',
        defaultPartnerName: 'Sarah',
      );

      expect(snapshot.activeBlockLabel, equals('Work'));
      expect(snapshot.activeBlockCategory, equals(TimeBlockCategory.work));
      expect(snapshot.nextOpenMinute, equals(17 * 60));
      expect(snapshot.upNext, hasLength(1));
      expect(snapshot.upNext.first.instanceId, equals('I-1'));
      expect(snapshot.upNext.first.startMinute, equals(17 * 60));
      expect(snapshot.incomingHelpRequests, hasLength(1));
      expect(
          snapshot.incomingHelpRequests.first.requestedByName, equals('Sarah'));

      final roundTrip = DayPlanTileSnapshot.fromJson(snapshot.toJson());
      expect(roundTrip.day, equals(monday));
      expect(roundTrip.timezoneOffsetMinutes, equals(-480));
      expect(roundTrip.completedTodayCount, equals(3));
      expect(roundTrip.remainingPendingCount, equals(1));
      expect(roundTrip.activeBlockLabel, equals('Work'));
      expect(roundTrip.activeBlockCategory, equals(TimeBlockCategory.work));
      expect(roundTrip.nextOpenMinute, equals(17 * 60));
      expect(roundTrip.upNext.first.title, equals('Unload Dishwasher'));
      expect(roundTrip.upNext.first.isFamily, isTrue);
      expect(roundTrip.incomingHelpRequests.first.requestId, equals('HR-1'));
      expect(roundTrip.familyId, equals('fam-1'));
      expect(roundTrip.defaultPartnerUserId, equals('partner-1'));
      expect(roundTrip.defaultPartnerName, equals('Sarah'));
    });

    test(
        'handles empty plan, negative maxUpNext, and out-of-range nowMinuteOfDay safely',
        () {
      const emptyPlan = DayPlanResult(
        day: monday,
        blocks: [],
        slots: [],
        proposal: DayPlanProposal(day: monday),
        totalOpenMinutes: 1440,
        usableBudgetMinutes: 1224,
        completedMinutes: 0,
        plannedMinutes: 0,
        borrowedFunMinutes: 0,
      );

      final snap = DayPlanTileSnapshot.fromPlan(
        plan: emptyPlan,
        generatedAt: DateTime.utc(2026, 12, 28, 12, 0),
        nowMinuteOfDay: -50,
        maxUpNext: -3,
      );

      expect(snap.activeBlockLabel, isNull);
      expect(snap.nextOpenMinute, isNull);
      expect(snap.upNext, isEmpty);
      expect(snap.incomingHelpRequests, isEmpty);
      expect(snap.hasMajorProposal, isFalse);
    });

    test(
        'merges overlapping and adjacent blocks to report accurate nextOpenMinute',
        () {
      const workBlock = DailyTimeBlock(
        id: 'work',
        label: 'Work',
        category: TimeBlockCategory.work,
        protection: TimeBlockProtection.hard,
        startMinute: 9 * 60,
        endMinute: 17 * 60,
      );
      const shortOverlapHard = DailyTimeBlock(
        id: 'standup',
        label: 'Standup',
        category: TimeBlockCategory.custom,
        protection: TimeBlockProtection.hard,
        startMinute: 10 * 60,
        endMinute: 11 * 60,
      );
      const adjacentCommute = DailyTimeBlock(
        id: 'commute',
        label: 'Commute',
        category: TimeBlockCategory.commute,
        protection: TimeBlockProtection.hard,
        startMinute: 17 * 60,
        endMinute: 17 * 60 + 30,
      );
      const softFun = DailyTimeBlock(
        id: 'fun',
        label: 'Fun',
        category: TimeBlockCategory.fun,
        protection: TimeBlockProtection.soft,
        startMinute: 10 * 60,
        endMinute: 12 * 60,
      );

      const plan = DayPlanResult(
        day: monday,
        blocks: [
          DayPlanBlockSpan(
            block: softFun,
            interval: TimeInterval(10 * 60, 12 * 60),
          ),
          DayPlanBlockSpan(
            block: shortOverlapHard,
            interval: TimeInterval(10 * 60, 11 * 60),
          ),
          DayPlanBlockSpan(
            block: workBlock,
            interval: TimeInterval(9 * 60, 17 * 60),
          ),
          DayPlanBlockSpan(
            block: adjacentCommute,
            interval: TimeInterval(17 * 60, 17 * 60 + 30),
          ),
        ],
        slots: [],
        proposal: DayPlanProposal(day: monday),
        totalOpenMinutes: 900,
        usableBudgetMinutes: 900,
        completedMinutes: 0,
        plannedMinutes: 0,
        borrowedFunMinutes: 0,
      );

      // At 10:30, Work (hard, ends 17:00) beats Soft Fun & shorter Standup,
      // and adjacent Commute pushes nextOpenMinute to 17:30!
      final snap = DayPlanTileSnapshot.fromPlan(
        plan: plan,
        generatedAt: DateTime.utc(2026, 12, 28, 10, 30),
        nowMinuteOfDay: 10 * 60 + 30,
      );

      expect(snap.activeBlockLabel, equals('Work'));
      expect(snap.activeBlockCategory, equals(TimeBlockCategory.work));
      expect(snap.nextOpenMinute, equals(17 * 60 + 30));
    });

    test(
        'fromJson degrades gracefully on malformed day and caps pending help requests to 2',
        () {
      final malformed1 = DayPlanTileSnapshot.fromJson({'day': 'not-a-date'});
      expect(malformed1.upNext, isEmpty);

      final malformed2 = DayPlanTileSnapshot.fromJson({
        'day': {'year': 'bad'},
        'upNext': ['not-a-map'],
        'incomingHelpRequests': [123],
      });
      expect(malformed2.upNext, isEmpty);
      expect(malformed2.incomingHelpRequests, isEmpty);

      final requests = List.generate(
        4,
        (i) => PartnerHelpRequest(
          id: 'HR-$i',
          familyId: 'fam-1',
          instanceId: 'I-$i',
          scheduleId: 'S-$i',
          isFamilyTask: true,
          taskTitle: 'Task $i',
          scheduledDate: monday,
          requestedByUserId: 'u2',
          requestedByName: 'Bob',
          targetUserId: 'u1',
          targetUserName: 'Alice',
          status:
              i == 0 ? PartnerHelpStatus.accepted : PartnerHelpStatus.pending,
          createdAt: DateTime.utc(2026, 12, 28, 10, i),
        ),
      );
      const emptyPlan = DayPlanResult(
        day: monday,
        blocks: [],
        slots: [],
        proposal: DayPlanProposal(day: monday),
        totalOpenMinutes: 600,
        usableBudgetMinutes: 600,
        completedMinutes: 0,
        plannedMinutes: 0,
        borrowedFunMinutes: 0,
      );
      final capped = DayPlanTileSnapshot.fromPlan(
        plan: emptyPlan,
        generatedAt: DateTime.utc(2026, 12, 28, 12, 0),
        nowMinuteOfDay: 12 * 60,
        incomingHelpRequests: requests,
      );
      expect(capped.incomingHelpRequests, hasLength(2));
      expect(capped.incomingHelpRequests.map((r) => r.requestId),
          ['HR-1', 'HR-2']);
    });
  });
}
