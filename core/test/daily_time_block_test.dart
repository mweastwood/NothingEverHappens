import 'package:core/core.dart';
import 'package:test/test.dart';

void main() {
  group('TimeInterval', () {
    test('merge combines overlapping and adjacent intervals', () {
      final merged = TimeInterval.merge(const [
        TimeInterval(600, 720),
        TimeInterval(540, 600),
        TimeInterval(700, 800),
        TimeInterval(900, 960),
      ]);
      expect(
        merged,
        equals(const [
          TimeInterval(540, 800),
          TimeInterval(900, 960),
        ]),
      );
      expect(TimeInterval.totalMinutes(merged), equals(320));
    });

    test('subtractAll carves cuts cleanly across multiple intervals', () {
      final remaining = TimeInterval.subtractAll(
        const [TimeInterval(0, 1440)],
        const [
          TimeInterval(0, 390),
          TimeInterval(540, 1020),
          TimeInterval(1350, 1440),
        ],
      );
      expect(
        remaining,
        equals(const [
          TimeInterval(390, 540),
          TimeInterval(1020, 1350),
        ]),
      );
    });
  });

  group('DailyTimeBlock', () {
    test('fun category defaults to soft protection and others to hard', () {
      expect(
        TimeBlockCategory.fun.defaultProtection,
        equals(TimeBlockProtection.soft),
      );
      expect(
        TimeBlockCategory.sleep.defaultProtection,
        equals(TimeBlockProtection.hard),
      );
      expect(
        TimeBlockCategory.work.defaultProtection,
        equals(TimeBlockProtection.hard),
      );
      expect(
        TimeBlockCategory.school.defaultProtection,
        equals(TimeBlockProtection.hard),
      );
    });

    test('handles overnight wrap correctly across weekday boundaries', () {
      // Friday-night-only late sleep: Fri 23:00 -> Sat 08:00
      const friNightSleep = DailyTimeBlock(
        id: 'fri_sleep',
        label: 'Late Sleep',
        category: TimeBlockCategory.sleep,
        daysOfWeek: {DateTime.friday},
        startMinute: 23 * 60,
        endMinute: 8 * 60,
      );

      // 2026-12-25 is a Friday
      const friday = CivilDay(year: 2026, month: 12, day: 25);
      const saturday = CivilDay(year: 2026, month: 12, day: 26);
      const thursday = CivilDay(year: 2026, month: 12, day: 24);

      expect(friNightSleep.wrapsOvernight, isTrue);
      // Thursday: neither Wed nor Thu is Friday
      expect(friNightSleep.intervalsForDay(thursday), isEmpty);
      // Friday: evening start [23:00, 24:00)
      expect(
        friNightSleep.intervalsForDay(friday),
        equals(const [TimeInterval(23 * 60, 1440)]),
      );
      // Saturday: morning tail [00:00, 08:00) because previous day (Fri) matched
      expect(
        friNightSleep.intervalsForDay(saturday),
        equals(const [TimeInterval(0, 8 * 60)]),
      );
    });

    test('JSON round-trip preserves all fields', () {
      final original = DailyTimeBlock.defaultBlocks();
      final decoded =
          original.map((b) => DailyTimeBlock.fromJson(b.toJson())).toList();
      expect(decoded, equals(original));
    });
  });

  group('UserSettings protected time blocks & capacity', () {
    test('soft blocks are clipped by overlapping hard blocks', () {
      final settings = UserSettings(
        hoursAvailable: 8.0,
        timeBlocks: const [
          DailyTimeBlock(
            id: 'work',
            label: 'Work',
            category: TimeBlockCategory.work,
            startMinute: 9 * 60,
            endMinute: 17 * 60,
          ),
          DailyTimeBlock(
            id: 'fun',
            label: 'Fun',
            category: TimeBlockCategory.fun,
            startMinute: 16 * 60,
            endMinute: 19 * 60,
          ),
        ],
      );
      const monday = CivilDay(year: 2026, month: 12, day: 28);
      final resolved = settings.resolveDayIntervals(monday);
      expect(resolved.hardBlocks, equals(const [TimeInterval(540, 1020)]));
      expect(resolved.softBlocks, equals(const [TimeInterval(1020, 1140)]));
    });

    test('derives effective capacity from time blocks minus buffer ratio', () {
      final settings = UserSettings(
        hoursAvailable: 8.0,
        timeBlocks: DailyTimeBlock.defaultBlocks(),
        planningBufferRatio: 0.15,
      );
      // Monday (2026-12-28):
      // Sleep: 0..390 (390m) + 1350..1440 (90m) = 480m
      // Work: 540..1020 = 480m
      // Fun (soft): 1170..1260 = 90m
      // Open without soft = 1440 - 480 - 480 - 90 = 390m (6.5h)
      // Minus 15% buffer = 390 * 0.85 = 331.5m = 5.525h
      final monCap =
          settings.getEffectiveCapacityHoursForDate(DateTime(2026, 12, 28));
      expect(monCap, closeTo(5.525, 0.001));

      // Saturday (2026-12-26): no Work block -> open = 1440 - 480 - 90 = 870m
      // Minus 15% buffer = 870 * 0.85 = 739.5m = 12.325h
      final satCap =
          settings.getEffectiveCapacityHoursForDate(DateTime(2026, 12, 26));
      expect(satCap, closeTo(12.325, 0.001));
    });

    test('falls back to legacy hoursAvailable when no time blocks configured',
        () {
      const settings = UserSettings(hoursAvailable: 6.5);
      expect(settings.hasConfiguredTimeBlocks, isFalse);
      expect(
        settings.getEffectiveCapacityHoursForDate(DateTime(2026, 12, 28)),
        equals(6.5),
      );
    });

    test('serializes and prunes dailyBlockOverrides older than 90 days', () {
      final now = DateTime(2026, 12, 25);
      final settings = UserSettings(
        hoursAvailable: 8.0,
        timeBlocks: DailyTimeBlock.defaultBlocks(),
        planningBufferRatio: 0.2,
        dailyBlockOverrides: const {
          '2026-01-01': [],
          '2026-12-28': [
            DailyTimeBlock(
              id: 'pto_sleep',
              label: 'Sleep In',
              category: TimeBlockCategory.sleep,
              startMinute: 23 * 60,
              endMinute: 9 * 60,
            ),
          ],
        },
      );

      final json = settings.toJson(now: now);
      final decoded = UserSettings.fromJson(json, now: now);

      expect(decoded.timeBlocks, equals(settings.timeBlocks));
      expect(decoded.planningBufferRatio, equals(0.2));
      expect(decoded.dailyBlockOverrides?.containsKey('2026-01-01'), isFalse);
      expect(decoded.dailyBlockOverrides?.containsKey('2026-12-28'), isTrue);
    });
  });
}
