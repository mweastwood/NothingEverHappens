import 'package:core/core.dart';
import 'package:test/test.dart';

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  group('PartnerHelpRequest', () {
    test('serializes and deserializes cleanly including ISO dates and enums',
        () {
      final created = DateTime.utc(2026, 12, 28, 16, 30);
      final responded = DateTime.utc(2026, 12, 28, 16, 42);
      final req = PartnerHelpRequest(
        id: 'HR-1',
        familyId: 'fam-1',
        instanceId: 'I-dinner',
        scheduleId: 'S-dinner',
        isFamilyTask: true,
        taskTitle: 'Prep Dinner',
        taskDescription: 'Pasta and salad',
        scheduledDate: monday,
        estimatedDurationMinutes: 45,
        requestedByUserId: 'uid_alice',
        requestedByName: 'Alice',
        targetUserId: 'uid_bob',
        targetUserName: 'Bob',
        reason: PartnerHelpReason.runningBehind,
        note: 'Stuck in traffic ~30m',
        status: PartnerHelpStatus.accepted,
        createdAt: created,
        respondedAt: responded,
        handoffInstanceId: 'I-handoff-1',
      );

      final roundTrip = PartnerHelpRequest.fromMap(req.toMap());
      expect(roundTrip.id, equals('HR-1'));
      expect(roundTrip.familyId, equals('fam-1'));
      expect(roundTrip.instanceId, equals('I-dinner'));
      expect(roundTrip.scheduleId, equals('S-dinner'));
      expect(roundTrip.isFamilyTask, isTrue);
      expect(roundTrip.taskTitle, equals('Prep Dinner'));
      expect(roundTrip.taskDescription, equals('Pasta and salad'));
      expect(roundTrip.scheduledDate, equals(monday));
      expect(roundTrip.estimatedDurationMinutes, equals(45));
      expect(roundTrip.requestedByUserId, equals('uid_alice'));
      expect(roundTrip.requestedByName, equals('Alice'));
      expect(roundTrip.targetUserId, equals('uid_bob'));
      expect(roundTrip.targetUserName, equals('Bob'));
      expect(roundTrip.reason, equals(PartnerHelpReason.runningBehind));
      expect(roundTrip.note, equals('Stuck in traffic ~30m'));
      expect(roundTrip.status, equals(PartnerHelpStatus.accepted));
      expect(roundTrip.createdAt, equals(created));
      expect(roundTrip.respondedAt, equals(responded));
      expect(roundTrip.handoffInstanceId, equals('I-handoff-1'));
    });

    test('parses string scheduledDate and trims empty notes to null', () {
      final parsed = PartnerHelpRequest.fromMap({
        'id': 'HR-2',
        'familyId': 'fam-1',
        'instanceId': 'I-1',
        'scheduleId': 'S-1',
        'taskTitle': 'Walk Dog',
        'scheduledDate': '2026-12-28',
        'requestedByUserId': 'u1',
        'targetUserId': 'u2',
        'reason': 'low_energy',
        'note': '   ',
        'status': 'declined',
        'createdAt': '2026-12-28T10:00:00.000Z',
      });

      expect(parsed.scheduledDate, equals(monday));
      expect(parsed.reason, equals(PartnerHelpReason.lowEnergy));
      expect(parsed.status, equals(PartnerHelpStatus.declined));
      expect(parsed.note, isNull);
    });
  });

  group('PartnerAvailabilityCalculator', () {
    UserSettings blockSettings({double bufferRatio = 0.0}) => UserSettings(
          hoursAvailable: 8.0,
          planningBufferRatio: bufferRatio,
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
              endMinute: 17 * 60 + 30,
            ),
            DailyTimeBlock(
              id: 'fun',
              label: 'Fun & Recharge',
              category: TimeBlockCategory.fun,
              startMinute: 19 * 60 + 30,
              endMinute: 21 * 60,
            ),
          ],
        );

    test(
      'detects active hard block and reports next free start and remaining open time',
      () {
        // At 4:00 PM on Monday, partner is in Work until 5:30 PM;
        // open intervals after 4 PM are 17:30..19:30 (120m) + 21:00..22:00 (60m) = 180m.
        final summary = PartnerAvailabilityCalculator.compute(
          partnerSettings: blockSettings(),
          day: monday,
          nowMinuteOfDay: 16 * 60,
        );

        expect(summary.hasTimeBlocks, isTrue);
        expect(summary.isCurrentlyBusy, isTrue);
        expect(summary.currentBlockLabel, equals('Work'));
        expect(summary.nextFreeStartMinute, equals(17 * 60 + 30));
        expect(summary.remainingOpenMinutes, equals(180));
        expect(summary.hasOpenTime, isTrue);
      },
    );

    test('respects daily capacity override (Away 0h)', () {
      final awaySettings = blockSettings().copyWith(
        dailyCapacityOverrides: {monday.toIso8601String(): 0.0},
      );
      final summary = PartnerAvailabilityCalculator.compute(
        partnerSettings: awaySettings,
        day: monday,
        nowMinuteOfDay: 18 * 60,
      );

      expect(summary.remainingOpenMinutes, equals(0));
      expect(summary.hasOpenTime, isFalse);
      expect(summary.nextFreeStartMinute, isNull);
      expect(summary.isCurrentlyBusy, isTrue);
    });

    test(
        'falls back gracefully to scalar capacity when no time blocks configured',
        () {
      const scalarSettings = UserSettings(
        hoursAvailable: 3.5,
      );
      final summary = PartnerAvailabilityCalculator.compute(
        partnerSettings: scalarSettings,
        day: monday,
        nowMinuteOfDay: 15 * 60,
      );

      expect(summary.hasTimeBlocks, isFalse);
      expect(summary.remainingOpenMinutes, equals(210));
      expect(summary.fallbackCapacityHours, equals(3.5));
      expect(summary.isCurrentlyBusy, isFalse);
    });

    test(
      'evaluating a future day (nowMinuteOfDay == null) reports full open time without midnight Sleep busy flag',
      () {
        // Full Monday open intervals: 07:00..09:00 (120m) + 17:30..19:30 (120m) + 21:00..22:00 (60m) = 300m
        final summary = PartnerAvailabilityCalculator.compute(
          partnerSettings: blockSettings(),
          day: monday.addDays(1),
          nowMinuteOfDay: null,
        );

        expect(summary.hasTimeBlocks, isTrue);
        expect(summary.isCurrentlyBusy, isFalse);
        expect(summary.currentBlockLabel, isNull);
        expect(summary.nextFreeStartMinute, equals(7 * 60));
        expect(summary.remainingOpenMinutes, equals(300));
      },
    );
  });

  group('InstanceStatusReason.partnerHandoff', () {
    test('round-trips via tryParse and is classified as a user action', () {
      expect(
        InstanceStatusReason.tryParse('partner_handoff'),
        equals(InstanceStatusReason.partnerHandoff),
      );
      expect(InstanceStatusReason.partnerHandoff.isUserAction, isTrue);
      expect(InstanceStatusReason.partnerHandoff.isSchedulerAction, isFalse);
    });
  });
}
