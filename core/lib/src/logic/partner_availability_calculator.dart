import '../models/civil_day.dart';
import '../models/daily_time_block.dart';
import '../models/user_settings.dart';

/// Concise summary of a family partner's open availability for a given day,
/// computed strictly from their family-readable [UserSettings] (without
/// accessing their private task instances).
class PartnerAvailabilitySummary {
  final CivilDay day;
  final bool hasTimeBlocks;

  /// Remaining non-hard, non-soft open minutes from `nowMinuteOfDay` through
  /// midnight on [day] (after applying the partner's breathing-room buffer or
  /// daily scalar override).
  final int remainingOpenMinutes;

  /// Earliest open minute of day `>= nowMinuteOfDay` when the partner is free
  /// (null if no open window remains on [day]).
  final int? nextFreeStartMinute;

  /// Whether the partner is currently inside a hard-protected block (e.g. Work,
  /// School, or Sleep) at `nowMinuteOfDay`.
  final bool isCurrentlyBusy;

  /// Label of the active hard block if [isCurrentlyBusy] is `true`.
  final String? currentBlockLabel;

  /// Fallback scalar capacity in hours when [hasTimeBlocks] is `false`.
  final double fallbackCapacityHours;

  const PartnerAvailabilitySummary({
    required this.day,
    required this.hasTimeBlocks,
    required this.remainingOpenMinutes,
    this.nextFreeStartMinute,
    this.isCurrentlyBusy = false,
    this.currentBlockLabel,
    this.fallbackCapacityHours = 0.0,
  });

  bool get hasOpenTime => remainingOpenMinutes > 0;
}

/// Pure-Dart calculator that summarizes a partner's remaining open time from
/// their [UserSettings] so the "Ask Partner for Help" sheet can display a
/// helpful availability hint (e.g. "Sarah has ~2h free after 5:30 PM").
abstract final class PartnerAvailabilityCalculator {
  /// Computes open availability on [day].
  ///
  /// Pass [nowMinuteOfDay] when evaluating *today* so elapsed time is cut off
  /// and an active hard block at the current minute (e.g. Work) is surfaced.
  /// Pass `null` when evaluating a *future* day so the full day's open time is
  /// reported without falsely flagging midnight Sleep as "currently busy".
  static PartnerAvailabilitySummary compute({
    required UserSettings partnerSettings,
    required CivilDay day,
    int? nowMinuteOfDay,
  }) {
    final isToday = nowMinuteOfDay != null;
    final safeNow = (nowMinuteOfDay ?? 0).clamp(0, 1440);
    final dateKey = day.toIso8601String();
    final hasOverrideBlocks = partnerSettings.dailyBlockOverrides != null &&
        partnerSettings.dailyBlockOverrides!.containsKey(dateKey);
    final hasBlockSchedule =
        partnerSettings.hasConfiguredTimeBlocks || hasOverrideBlocks;
    final scalarOverrideHours =
        partnerSettings.dailyCapacityOverrides?[dateKey];

    if (!hasBlockSchedule) {
      final capHours =
          partnerSettings.getEffectiveCapacityHoursForDate(day.toDateTime());
      final capMinutes = (capHours * 60.0).round().clamp(0, 1440);
      return PartnerAvailabilitySummary(
        day: day,
        hasTimeBlocks: false,
        remainingOpenMinutes: capMinutes,
        nextFreeStartMinute: capMinutes > 0 ? safeNow : null,
        isCurrentlyBusy: capMinutes == 0,
        fallbackCapacityHours: capHours,
      );
    }

    final resolved = partnerSettings.resolveDayIntervals(day);
    final pastCut =
        safeNow > 0 ? [TimeInterval(0, safeNow)] : const <TimeInterval>[];
    final remainingOpen =
        TimeInterval.subtractAll(resolved.openWithoutSoft, pastCut);
    final rawRemainingMinutes = TimeInterval.totalMinutes(remainingOpen);

    final safeBuffer = partnerSettings.planningBufferRatio.clamp(0.0, 0.5);
    int usableRemaining;
    if (scalarOverrideHours != null) {
      final overrideMins = (scalarOverrideHours * 60.0).round().clamp(0, 1440);
      usableRemaining = overrideMins < rawRemainingMinutes
          ? overrideMins
          : rawRemainingMinutes;
    } else {
      usableRemaining = (rawRemainingMinutes * (1.0 - safeBuffer)).round();
    }

    // Only check whether the partner is currently inside a hard block when
    // evaluating today at a specific minute of day.
    String? activeHardLabel;
    if (isToday) {
      final activeBlocks = partnerSettings.getTimeBlocksForDate(day);
      for (final block in activeBlocks) {
        if (!block.enabled || block.protection != TimeBlockProtection.hard) {
          continue;
        }
        for (final interval in block.intervalsForDay(
          day,
          ignoreDaysOfWeek: hasOverrideBlocks,
        )) {
          if (safeNow >= interval.startMinute && safeNow < interval.endMinute) {
            activeHardLabel = block.label;
            break;
          }
        }
        if (activeHardLabel != null) break;
      }
    }

    final int? nextFreeStart = (usableRemaining > 0 && remainingOpen.isNotEmpty)
        ? remainingOpen.first.startMinute
        : null;

    return PartnerAvailabilitySummary(
      day: day,
      hasTimeBlocks: true,
      remainingOpenMinutes: usableRemaining,
      nextFreeStartMinute: nextFreeStart,
      isCurrentlyBusy: isToday
          ? (activeHardLabel != null || usableRemaining == 0)
          : usableRemaining == 0,
      currentBlockLabel: activeHardLabel,
      fallbackCapacityHours: usableRemaining / 60.0,
    );
  }
}
