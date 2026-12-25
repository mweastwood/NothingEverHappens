import 'package:collection/collection.dart';
import '../logic/core_clock.dart';
import 'civil_day.dart';
import 'daily_time_block.dart';
import 'first_day_of_week.dart';

class UserSettings {
  static const double defaultPlanningBufferRatio = 0.15;

  final double hoursAvailable;
  final bool showLastSpawnedDate;
  final FirstDayOfWeek firstDayOfWeek;
  final List<({String column, bool ascending})>? taskListSort;
  final List<({String column, bool ascending})>? scheduleListSort;
  final Map<String, double>? defaultDailyCapacity;
  final Map<String, double>? dailyCapacityOverrides;
  final String? lastCapacityConfirmedWeek;
  final bool showTaskListSortBar;
  final bool showScheduleListSortBar;
  final bool telemetryEnabled;
  final bool crashReportingEnabled;
  final List<String>? acknowledgedMissedTaskCommunications;

  /// Recurring protected life blocks (Sleep, Work, School, Fun, etc.).
  final List<DailyTimeBlock>? timeBlocks;

  /// Date-specific (`YYYY-MM-DD`) block overrides (e.g. PTO, sick day, late night).
  final Map<String, List<DailyTimeBlock>>? dailyBlockOverrides;

  /// Fraction of open non-blocked time reserved as breathing room (`0.0..0.5`).
  final double planningBufferRatio;

  const UserSettings({
    required this.hoursAvailable,
    this.showLastSpawnedDate = false,
    this.firstDayOfWeek = FirstDayOfWeek.sunday,
    this.taskListSort,
    this.scheduleListSort,
    this.defaultDailyCapacity,
    this.dailyCapacityOverrides,
    this.lastCapacityConfirmedWeek,
    this.showTaskListSortBar = true,
    this.showScheduleListSortBar = true,
    this.telemetryEnabled = true,
    this.crashReportingEnabled = true,
    this.acknowledgedMissedTaskCommunications,
    this.timeBlocks,
    this.dailyBlockOverrides,
    this.planningBufferRatio = defaultPlanningBufferRatio,
  });

  /// Whether the user has configured at least one enabled protected time block.
  bool get hasConfiguredTimeBlocks =>
      timeBlocks != null && timeBlocks!.any((b) => b.enabled);

  static String _formatDateKey(DateTime date) =>
      '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';

  /// Returns the active [DailyTimeBlock] definitions applicable on [day],
  /// preferring any explicit [dailyBlockOverrides] for that date.
  List<DailyTimeBlock> getTimeBlocksForDate(CivilDay day) {
    final dateKey = _formatDateKey(day.toDateTime());
    if (dailyBlockOverrides != null &&
        dailyBlockOverrides!.containsKey(dateKey)) {
      return dailyBlockOverrides![dateKey]!;
    }
    return timeBlocks ?? const [];
  }

  /// Resolves merged hard/soft blocked intervals and open scheduling windows
  /// for [day] across the 24-hour `[0, 1440)` timeline.
  ({
    List<TimeInterval> hardBlocks,
    List<TimeInterval> softBlocks,
    List<TimeInterval> openWithoutSoft,
    List<TimeInterval> openIncludingSoft,
  }) resolveDayIntervals(CivilDay day) {
    final dateKey = _formatDateKey(day.toDateTime());
    final hasDateOverride = dailyBlockOverrides != null &&
        dailyBlockOverrides!.containsKey(dateKey);
    final blocks = getTimeBlocksForDate(day);

    final rawHard = <TimeInterval>[];
    final rawSoft = <TimeInterval>[];

    for (final block in blocks) {
      if (!block.enabled) continue;
      final intervals = block.intervalsForDay(
        day,
        ignoreDaysOfWeek: hasDateOverride,
      );
      if (block.protection == TimeBlockProtection.hard) {
        rawHard.addAll(intervals);
      } else {
        rawSoft.addAll(intervals);
      }
    }

    final hardBlocks = TimeInterval.merge(rawHard);
    // Soft blocks never override hard blocks; clip any overlap with hard blocks.
    final softBlocks = TimeInterval.subtractAll(rawSoft, hardBlocks);
    const fullDay = [TimeInterval(0, 1440)];
    final openIncludingSoft = TimeInterval.subtractAll(fullDay, hardBlocks);
    final openWithoutSoft =
        TimeInterval.subtractAll(openIncludingSoft, softBlocks);

    return (
      hardBlocks: hardBlocks,
      softBlocks: softBlocks,
      openWithoutSoft: openWithoutSoft,
      openIncludingSoft: openIncludingSoft,
    );
  }

  /// Returns the legacy scalar daily capacity for [date] (respecting per-date
  /// overrides and weekday templates).
  double getCapacityForDate(DateTime date) {
    final dateStr = _formatDateKey(date);
    if (dailyCapacityOverrides != null &&
        dailyCapacityOverrides!.containsKey(dateStr)) {
      return dailyCapacityOverrides![dateStr]!;
    }
    final weekdayStr = date.weekday.toString();
    if (defaultDailyCapacity != null &&
        defaultDailyCapacity!.containsKey(weekdayStr)) {
      return defaultDailyCapacity![weekdayStr]!;
    }
    return hoursAvailable;
  }

  /// Returns the realistic usable capacity in hours for [date].
  ///
  /// When the user has configured protected [timeBlocks] (or a date override
  /// in [dailyBlockOverrides]) and has NOT explicitly set a scalar override in
  /// [dailyCapacityOverrides] for [date], usable capacity is derived from open
  /// unblocked minutes (excluding both hard and soft-protected blocks) minus
  /// [planningBufferRatio]. Otherwise falls back to [getCapacityForDate].
  double getEffectiveCapacityHoursForDate(DateTime date) {
    final dateStr = _formatDateKey(date);
    if (dailyCapacityOverrides != null &&
        dailyCapacityOverrides!.containsKey(dateStr)) {
      return dailyCapacityOverrides![dateStr]!;
    }
    final hasDateBlockOverride = dailyBlockOverrides != null &&
        dailyBlockOverrides!.containsKey(dateStr);
    if (!hasDateBlockOverride && !hasConfiguredTimeBlocks) {
      return getCapacityForDate(date);
    }
    final day = CivilDay.fromDateTime(date);
    final resolved = resolveDayIntervals(day);
    final openMinutes = TimeInterval.totalMinutes(resolved.openWithoutSoft);
    final safeBuffer = planningBufferRatio.clamp(0.0, 0.5);
    return (openMinutes * (1.0 - safeBuffer)) / 60.0;
  }

  static List<String>? _pruneAcknowledgedCommunications(
    List<String>? comms,
    DateTime now,
  ) {
    if (comms == null || comms.isEmpty) return comms;

    final cutoffDate = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(const Duration(days: 30));
    final cutoffStr = _formatDateKey(cutoffDate);

    final pruned = <String>[];
    for (final entry in comms) {
      final lastColon = entry.lastIndexOf(':');
      if (lastColon != -1 && lastColon < entry.length - 1) {
        final dateStr = entry.substring(lastColon + 1);
        if (dateStr.compareTo(cutoffStr) >= 0) {
          pruned.add(entry);
        }
      } else {
        pruned.add(entry);
      }
    }
    return pruned;
  }

  static Map<String, double>? _pruneOverrides(
    Map<String, double>? overrides,
    DateTime now,
  ) {
    if (overrides == null || overrides.isEmpty) return overrides;

    final cutoffDate = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(const Duration(days: 90));
    final cutoffStr = _formatDateKey(cutoffDate);

    final pruned = <String, double>{};
    for (final entry in overrides.entries) {
      if (entry.key.compareTo(cutoffStr) >= 0) {
        pruned[entry.key] = entry.value;
      }
    }
    return pruned;
  }

  static Map<String, List<DailyTimeBlock>>? _pruneBlockOverrides(
    Map<String, List<DailyTimeBlock>>? overrides,
    DateTime now,
  ) {
    if (overrides == null || overrides.isEmpty) return overrides;

    final cutoffDate = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(const Duration(days: 90));
    final cutoffStr = _formatDateKey(cutoffDate);

    final pruned = <String, List<DailyTimeBlock>>{};
    for (final entry in overrides.entries) {
      if (entry.key.compareTo(cutoffStr) >= 0) {
        pruned[entry.key] = entry.value;
      }
    }
    return pruned;
  }

  factory UserSettings.fromJson(Map<String, dynamic> json, {DateTime? now}) {
    final effectiveNow = now ?? CoreClock.now;
    final taskListSortJson = json['taskListSort'] as List<dynamic>?;
    final taskListSort = taskListSortJson?.map((e) {
      final map = Map<String, dynamic>.from(e as Map);
      return (
        column: map['column'] as String,
        ascending: map['ascending'] as bool,
      );
    }).toList();

    final scheduleListSortJson = json['scheduleListSort'] as List<dynamic>?;
    final scheduleListSort = scheduleListSortJson?.map((e) {
      final map = Map<String, dynamic>.from(e as Map);
      return (
        column: map['column'] as String,
        ascending: map['ascending'] as bool,
      );
    }).toList();

    final defaultDailyCapacityRaw = json['defaultDailyCapacity'] as Map?;
    final defaultDailyCapacity = defaultDailyCapacityRaw != null
        ? Map<String, dynamic>.from(
            defaultDailyCapacityRaw,
          ).map((k, v) => MapEntry(k.toString(), (v as num).toDouble()))
        : null;

    final dailyCapacityOverridesRaw = json['dailyCapacityOverrides'] as Map?;
    final parsedOverrides = dailyCapacityOverridesRaw != null
        ? Map<String, dynamic>.from(
            dailyCapacityOverridesRaw,
          ).map((k, v) => MapEntry(k.toString(), (v as num).toDouble()))
        : null;
    final dailyCapacityOverrides = _pruneOverrides(
      parsedOverrides,
      effectiveNow,
    );

    final acknowledgedMissedTaskCommunicationsRaw =
        json['acknowledgedMissedTaskCommunications'] as List<dynamic>?;
    final parsedAcknowledgedComms = acknowledgedMissedTaskCommunicationsRaw
        ?.map((e) => e.toString())
        .toList();
    final acknowledgedMissedTaskCommunications =
        _pruneAcknowledgedCommunications(parsedAcknowledgedComms, effectiveNow);

    final timeBlocksRaw = json['timeBlocks'] as List<dynamic>?;
    final timeBlocks = timeBlocksRaw
        ?.map(
          (item) => DailyTimeBlock.fromJson(
            Map<String, dynamic>.from(item as Map),
          ),
        )
        .toList();

    final dailyBlockOverridesRaw = json['dailyBlockOverrides'] as Map?;
    final parsedBlockOverrides = dailyBlockOverridesRaw != null
        ? Map<String, dynamic>.from(dailyBlockOverridesRaw).map(
            (k, v) => MapEntry(
              k.toString(),
              (v as List<dynamic>)
                  .map(
                    (item) => DailyTimeBlock.fromJson(
                      Map<String, dynamic>.from(item as Map),
                    ),
                  )
                  .toList(),
            ),
          )
        : null;
    final dailyBlockOverrides = _pruneBlockOverrides(
      parsedBlockOverrides,
      effectiveNow,
    );

    final rawBuffer = (json['planningBufferRatio'] as num?)?.toDouble() ??
        defaultPlanningBufferRatio;
    final planningBufferRatio = rawBuffer.clamp(0.0, 0.5);

    return UserSettings(
      hoursAvailable: (json['hoursAvailable'] as num?)?.toDouble() ?? 8.0,
      showLastSpawnedDate: json['showLastSpawnedDate'] as bool? ?? false,
      firstDayOfWeek: FirstDayOfWeek.fromString(json['firstDayOfWeek']),
      taskListSort: taskListSort,
      scheduleListSort: scheduleListSort,
      defaultDailyCapacity: defaultDailyCapacity,
      dailyCapacityOverrides: dailyCapacityOverrides,
      lastCapacityConfirmedWeek: json['lastCapacityConfirmedWeek'] as String?,
      showTaskListSortBar: json['showTaskListSortBar'] as bool? ?? true,
      showScheduleListSortBar: json['showScheduleListSortBar'] as bool? ?? true,
      telemetryEnabled: json['telemetryEnabled'] as bool? ?? true,
      crashReportingEnabled: json['crashReportingEnabled'] as bool? ?? true,
      acknowledgedMissedTaskCommunications:
          acknowledgedMissedTaskCommunications,
      timeBlocks: timeBlocks,
      dailyBlockOverrides: dailyBlockOverrides,
      planningBufferRatio: planningBufferRatio,
    );
  }

  Map<String, dynamic> toJson({DateTime? now}) {
    final effectiveNow = now ?? CoreClock.now;
    final prunedOverrides = _pruneOverrides(
      dailyCapacityOverrides,
      effectiveNow,
    );
    final prunedComms = _pruneAcknowledgedCommunications(
      acknowledgedMissedTaskCommunications,
      effectiveNow,
    );
    final prunedBlockOverrides = _pruneBlockOverrides(
      dailyBlockOverrides,
      effectiveNow,
    );
    return {
      'hoursAvailable': hoursAvailable,
      'showLastSpawnedDate': showLastSpawnedDate,
      'firstDayOfWeek': firstDayOfWeek.name,
      if (taskListSort != null)
        'taskListSort': taskListSort!
            .map((e) => {'column': e.column, 'ascending': e.ascending})
            .toList(),
      if (scheduleListSort != null)
        'scheduleListSort': scheduleListSort!
            .map((e) => {'column': e.column, 'ascending': e.ascending})
            .toList(),
      if (defaultDailyCapacity != null)
        'defaultDailyCapacity': defaultDailyCapacity,
      if (prunedOverrides != null) 'dailyCapacityOverrides': prunedOverrides,
      if (lastCapacityConfirmedWeek != null)
        'lastCapacityConfirmedWeek': lastCapacityConfirmedWeek,
      'showTaskListSortBar': showTaskListSortBar,
      'showScheduleListSortBar': showScheduleListSortBar,
      'telemetryEnabled': telemetryEnabled,
      'crashReportingEnabled': crashReportingEnabled,
      if (prunedComms != null)
        'acknowledgedMissedTaskCommunications': prunedComms,
      if (timeBlocks != null)
        'timeBlocks': timeBlocks!.map((b) => b.toJson()).toList(),
      if (prunedBlockOverrides != null)
        'dailyBlockOverrides': prunedBlockOverrides.map(
          (k, v) => MapEntry(k, v.map((b) => b.toJson()).toList()),
        ),
      if (planningBufferRatio != defaultPlanningBufferRatio)
        'planningBufferRatio': planningBufferRatio,
    };
  }

  UserSettings copyWith({
    double? hoursAvailable,
    bool? showLastSpawnedDate,
    FirstDayOfWeek? firstDayOfWeek,
    List<({String column, bool ascending})>? taskListSort,
    List<({String column, bool ascending})>? scheduleListSort,
    Map<String, double>? defaultDailyCapacity,
    Map<String, double>? dailyCapacityOverrides,
    String? lastCapacityConfirmedWeek,
    bool? showTaskListSortBar,
    bool? showScheduleListSortBar,
    bool? telemetryEnabled,
    bool? crashReportingEnabled,
    List<String>? acknowledgedMissedTaskCommunications,
    List<DailyTimeBlock>? timeBlocks,
    bool clearTimeBlocks = false,
    Map<String, List<DailyTimeBlock>>? dailyBlockOverrides,
    bool clearDailyBlockOverrides = false,
    double? planningBufferRatio,
    DateTime? now,
  }) {
    final effectiveNow = now ?? CoreClock.now;
    return UserSettings(
      hoursAvailable: hoursAvailable ?? this.hoursAvailable,
      showLastSpawnedDate: showLastSpawnedDate ?? this.showLastSpawnedDate,
      firstDayOfWeek: firstDayOfWeek ?? this.firstDayOfWeek,
      taskListSort: taskListSort ?? this.taskListSort,
      scheduleListSort: scheduleListSort ?? this.scheduleListSort,
      defaultDailyCapacity: defaultDailyCapacity ?? this.defaultDailyCapacity,
      dailyCapacityOverrides: _pruneOverrides(
        dailyCapacityOverrides ?? this.dailyCapacityOverrides,
        effectiveNow,
      ),
      lastCapacityConfirmedWeek:
          lastCapacityConfirmedWeek ?? this.lastCapacityConfirmedWeek,
      showTaskListSortBar: showTaskListSortBar ?? this.showTaskListSortBar,
      showScheduleListSortBar:
          showScheduleListSortBar ?? this.showScheduleListSortBar,
      telemetryEnabled: telemetryEnabled ?? this.telemetryEnabled,
      crashReportingEnabled:
          crashReportingEnabled ?? this.crashReportingEnabled,
      acknowledgedMissedTaskCommunications: _pruneAcknowledgedCommunications(
        acknowledgedMissedTaskCommunications ??
            this.acknowledgedMissedTaskCommunications,
        effectiveNow,
      ),
      timeBlocks: clearTimeBlocks ? null : (timeBlocks ?? this.timeBlocks),
      dailyBlockOverrides: clearDailyBlockOverrides
          ? null
          : _pruneBlockOverrides(
              dailyBlockOverrides ?? this.dailyBlockOverrides,
              effectiveNow,
            ),
      planningBufferRatio:
          (planningBufferRatio ?? this.planningBufferRatio).clamp(0.0, 0.5),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! UserSettings) return false;
    if (runtimeType != other.runtimeType) return false;
    return hoursAvailable == other.hoursAvailable &&
        showLastSpawnedDate == other.showLastSpawnedDate &&
        firstDayOfWeek == other.firstDayOfWeek &&
        const ListEquality().equals(taskListSort, other.taskListSort) &&
        const ListEquality().equals(scheduleListSort, other.scheduleListSort) &&
        const MapEquality()
            .equals(defaultDailyCapacity, other.defaultDailyCapacity) &&
        const MapEquality()
            .equals(dailyCapacityOverrides, other.dailyCapacityOverrides) &&
        lastCapacityConfirmedWeek == other.lastCapacityConfirmedWeek &&
        showTaskListSortBar == other.showTaskListSortBar &&
        showScheduleListSortBar == other.showScheduleListSortBar &&
        telemetryEnabled == other.telemetryEnabled &&
        crashReportingEnabled == other.crashReportingEnabled &&
        const ListEquality().equals(
          acknowledgedMissedTaskCommunications,
          other.acknowledgedMissedTaskCommunications,
        ) &&
        const ListEquality<DailyTimeBlock>()
            .equals(timeBlocks, other.timeBlocks) &&
        const MapEquality<String, List<DailyTimeBlock>>(
          values: ListEquality<DailyTimeBlock>(),
        ).equals(dailyBlockOverrides, other.dailyBlockOverrides) &&
        planningBufferRatio == other.planningBufferRatio;
  }

  @override
  int get hashCode => Object.hash(
        hoursAvailable,
        showLastSpawnedDate,
        firstDayOfWeek,
        taskListSort != null ? Object.hashAll(taskListSort!) : null,
        scheduleListSort != null ? Object.hashAll(scheduleListSort!) : null,
        const MapEquality().hash(defaultDailyCapacity),
        const MapEquality().hash(dailyCapacityOverrides),
        lastCapacityConfirmedWeek,
        showTaskListSortBar,
        showScheduleListSortBar,
        telemetryEnabled,
        crashReportingEnabled,
        acknowledgedMissedTaskCommunications != null
            ? Object.hashAll(acknowledgedMissedTaskCommunications!)
            : null,
        timeBlocks != null ? Object.hashAll(timeBlocks!) : null,
        const MapEquality<String, List<DailyTimeBlock>>(
          values: ListEquality<DailyTimeBlock>(),
        ).hash(dailyBlockOverrides),
        planningBufferRatio,
      );
}
