import 'package:collection/collection.dart';

import 'civil_day.dart';

/// Semantic category for a recurring or single-day protected time block.
enum TimeBlockCategory {
  sleep,
  work,
  school,
  fun,
  commute,
  custom;

  String toJson() => name;

  /// Default protection strength for this category.
  ///
  /// Fun/recharge blocks default to [TimeBlockProtection.soft] so the planner
  /// protects them ahead of flexible chores while still allowing critical
  /// must-do deadlines to borrow from them with an explicit confirmation prompt.
  TimeBlockProtection get defaultProtection => this == TimeBlockCategory.fun
      ? TimeBlockProtection.soft
      : TimeBlockProtection.hard;

  static TimeBlockCategory fromString(String? value) {
    switch (value?.toLowerCase()) {
      case 'sleep':
        return TimeBlockCategory.sleep;
      case 'work':
        return TimeBlockCategory.work;
      case 'school':
        return TimeBlockCategory.school;
      case 'fun':
        return TimeBlockCategory.fun;
      case 'commute':
        return TimeBlockCategory.commute;
      case 'custom':
      default:
        return TimeBlockCategory.custom;
    }
  }
}

/// Strength with which a [DailyTimeBlock] resists task scheduling.
enum TimeBlockProtection {
  /// Tasks are never auto-scheduled inside this block (e.g., Sleep, Work, School).
  hard,

  /// Protected ahead of flexible/skippable tasks; only borrowed for must-do
  /// deadlines that have no other open slot, always flagged in proposals.
  soft;

  String toJson() => name;

  static TimeBlockProtection fromString(
    String? value, {
    TimeBlockProtection fallback = TimeBlockProtection.hard,
  }) {
    switch (value?.toLowerCase()) {
      case 'hard':
        return TimeBlockProtection.hard;
      case 'soft':
        return TimeBlockProtection.soft;
      default:
        return fallback;
    }
  }
}

/// Half-open `[startMinute, endMinute)` interval within a single 24-hour day
/// (`0 <= startMinute < endMinute <= 1440`).
class TimeInterval {
  final int startMinute;
  final int endMinute;

  const TimeInterval(this.startMinute, this.endMinute)
      : assert(startMinute >= 0 && startMinute < 1440),
        assert(endMinute > startMinute && endMinute <= 1440);

  int get durationMinutes => endMinute - startMinute;

  bool overlaps(TimeInterval other) =>
      startMinute < other.endMinute && other.startMinute < endMinute;

  /// Returns the portions of `this` that are not covered by [cut].
  List<TimeInterval> subtract(TimeInterval cut) {
    if (!overlaps(cut)) return [this];
    final result = <TimeInterval>[];
    if (cut.startMinute > startMinute) {
      result.add(TimeInterval(startMinute, cut.startMinute));
    }
    if (cut.endMinute < endMinute) {
      result.add(TimeInterval(cut.endMinute, endMinute));
    }
    return result;
  }

  /// Sorts and merges overlapping or adjacent intervals.
  static List<TimeInterval> merge(Iterable<TimeInterval> intervals) {
    final sorted = intervals.toList()
      ..sort((a, b) {
        final cmp = a.startMinute.compareTo(b.startMinute);
        return cmp != 0 ? cmp : a.endMinute.compareTo(b.endMinute);
      });
    if (sorted.isEmpty) return const [];

    final merged = <TimeInterval>[sorted.first];
    for (int i = 1; i < sorted.length; i++) {
      final curr = sorted[i];
      final last = merged.last;
      if (curr.startMinute <= last.endMinute) {
        merged[merged.length - 1] = TimeInterval(
          last.startMinute,
          curr.endMinute > last.endMinute ? curr.endMinute : last.endMinute,
        );
      } else {
        merged.add(curr);
      }
    }
    return merged;
  }

  /// Subtracts all [cuts] from [base] intervals, returning sorted non-overlapping
  /// remaining intervals.
  static List<TimeInterval> subtractAll(
    Iterable<TimeInterval> base,
    Iterable<TimeInterval> cuts,
  ) {
    var current = merge(base);
    final mergedCuts = merge(cuts);
    for (final cut in mergedCuts) {
      final next = <TimeInterval>[];
      for (final interval in current) {
        next.addAll(interval.subtract(cut));
      }
      current = next;
      if (current.isEmpty) break;
    }
    return current;
  }

  static int totalMinutes(Iterable<TimeInterval> intervals) {
    int total = 0;
    for (final interval in merge(intervals)) {
      total += interval.durationMinutes;
    }
    return total;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TimeInterval &&
          startMinute == other.startMinute &&
          endMinute == other.endMinute;

  @override
  int get hashCode => Object.hash(startMinute, endMinute);

  @override
  String toString() => 'TimeInterval($startMinute..$endMinute)';
}

/// A recurring (or single-day override) protected time block representing life
/// commitments such as sleep, work, school, or protected fun/recharge time.
///
/// Supports overnight blocks where [endMinute] < [startMinute] (e.g., Sleep
/// from `22:30` = 1350 to `06:30` = 390).
class DailyTimeBlock {
  static const Set<int> allDays = {1, 2, 3, 4, 5, 6, 7};
  static const Set<int> weekdays = {1, 2, 3, 4, 5};
  static const Set<int> weekends = {6, 7};

  final String id;
  final String label;
  final TimeBlockCategory category;

  /// ISO weekdays (1 = Monday .. 7 = Sunday) on which this block starts.
  final Set<int> daysOfWeek;

  /// Start minute of the day in `[0, 1439]`.
  final int startMinute;

  /// End minute of the day in `[1, 1440]`. When `< startMinute`, the block
  /// wraps overnight across midnight into the next morning.
  final int endMinute;

  final TimeBlockProtection protection;
  final bool enabled;

  const DailyTimeBlock({
    required this.id,
    required this.label,
    required this.category,
    this.daysOfWeek = allDays,
    required this.startMinute,
    required this.endMinute,
    TimeBlockProtection? protection,
    this.enabled = true,
  }) : protection = protection ??
            (category == TimeBlockCategory.fun
                ? TimeBlockProtection.soft
                : TimeBlockProtection.hard);

  bool get wrapsOvernight => endMinute < startMinute;

  /// Default starter template for new users configuring their daily schedule:
  /// - Sleep: Daily 10:30 PM – 6:30 AM (hard)
  /// - Work: Mon–Fri 9:00 AM – 5:00 PM (hard)
  /// - Recharge / Fun: Daily 7:30 PM – 9:00 PM (soft)
  static List<DailyTimeBlock> defaultBlocks() => const [
        DailyTimeBlock(
          id: 'block_sleep',
          label: 'Sleep',
          category: TimeBlockCategory.sleep,
          daysOfWeek: allDays,
          startMinute: 22 * 60 + 30,
          endMinute: 6 * 60 + 30,
          protection: TimeBlockProtection.hard,
        ),
        DailyTimeBlock(
          id: 'block_work',
          label: 'Work',
          category: TimeBlockCategory.work,
          daysOfWeek: weekdays,
          startMinute: 9 * 60,
          endMinute: 17 * 60,
          protection: TimeBlockProtection.hard,
        ),
        DailyTimeBlock(
          id: 'block_fun',
          label: 'Fun & Recharge',
          category: TimeBlockCategory.fun,
          daysOfWeek: allDays,
          startMinute: 19 * 60 + 30,
          endMinute: 21 * 60,
          protection: TimeBlockProtection.soft,
        ),
      ];

  /// Resolves the active [TimeInterval]s contributed by this block on [day].
  ///
  /// For overnight blocks (`endMinute < startMinute`), the morning tail
  /// `[0, endMinute)` applies when the *previous* day is in [daysOfWeek], and
  /// the evening start `[startMinute, 1440)` applies when [day] is in [daysOfWeek].
  List<TimeInterval> intervalsForDay(CivilDay day,
      {bool ignoreDaysOfWeek = false}) {
    if (!enabled) return const [];
    final safeStart = startMinute.clamp(0, 1439);
    final safeEnd = endMinute.clamp(0, 1440);
    if (safeStart == safeEnd) return const [];

    final dayWeekday = day.toDateTime().weekday;
    if (safeStart < safeEnd) {
      if (!ignoreDaysOfWeek && !daysOfWeek.contains(dayWeekday)) {
        return const [];
      }
      return [TimeInterval(safeStart, safeEnd)];
    }

    // Overnight block: e.g. 22:30 (1350) -> 06:30 (390)
    final result = <TimeInterval>[];
    final prevWeekday = day.addDays(-1).toDateTime().weekday;
    if (safeEnd > 0 && (ignoreDaysOfWeek || daysOfWeek.contains(prevWeekday))) {
      result.add(TimeInterval(0, safeEnd));
    }
    if (safeStart < 1440 &&
        (ignoreDaysOfWeek || daysOfWeek.contains(dayWeekday))) {
      result.add(TimeInterval(safeStart, 1440));
    }
    return result;
  }

  factory DailyTimeBlock.fromJson(Map<String, dynamic> json) {
    final category = TimeBlockCategory.fromString(json['category'] as String?);
    final daysRaw = json['daysOfWeek'] as List<dynamic>?;
    final days = daysRaw != null
        ? daysRaw
            .map((d) => (d as num).toInt())
            .where((d) => d >= 1 && d <= 7)
            .toSet()
        : allDays;
    final startMin =
        ((json['startMinute'] as num?)?.toInt() ?? 0).clamp(0, 1439);
    final endMin = ((json['endMinute'] as num?)?.toInt() ?? 60).clamp(0, 1440);
    return DailyTimeBlock(
      id: json['id'] as String? ?? 'block_${category.name}',
      label: (json['label'] as String?)?.trim().isNotEmpty == true
          ? (json['label'] as String).trim()
          : category.name,
      category: category,
      daysOfWeek: days.isEmpty ? allDays : days,
      startMinute: startMin,
      endMinute: endMin,
      protection: TimeBlockProtection.fromString(
        json['protection'] as String?,
        fallback: category.defaultProtection,
      ),
      enabled: json['enabled'] as bool? ?? true,
    );
  }

  Map<String, dynamic> toJson() {
    final sortedDays = daysOfWeek.toList()..sort();
    return {
      'id': id,
      'label': label,
      'category': category.toJson(),
      'daysOfWeek': sortedDays,
      'startMinute': startMinute,
      'endMinute': endMinute,
      'protection': protection.toJson(),
      'enabled': enabled,
    };
  }

  DailyTimeBlock copyWith({
    String? id,
    String? label,
    TimeBlockCategory? category,
    Set<int>? daysOfWeek,
    int? startMinute,
    int? endMinute,
    TimeBlockProtection? protection,
    bool? enabled,
  }) {
    return DailyTimeBlock(
      id: id ?? this.id,
      label: label ?? this.label,
      category: category ?? this.category,
      daysOfWeek: daysOfWeek ?? this.daysOfWeek,
      startMinute: startMinute ?? this.startMinute,
      endMinute: endMinute ?? this.endMinute,
      protection: protection ?? this.protection,
      enabled: enabled ?? this.enabled,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DailyTimeBlock &&
        other.id == id &&
        other.label == label &&
        other.category == category &&
        const SetEquality<int>().equals(other.daysOfWeek, daysOfWeek) &&
        other.startMinute == startMinute &&
        other.endMinute == endMinute &&
        other.protection == protection &&
        other.enabled == enabled;
  }

  @override
  int get hashCode => Object.hash(
        id,
        label,
        category,
        const SetEquality<int>().hash(daysOfWeek),
        startMinute,
        endMinute,
        protection,
        enabled,
      );
}
