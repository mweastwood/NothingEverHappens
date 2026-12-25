import 'package:collection/collection.dart';
import 'package:uuid/uuid.dart';

import 'civil_day.dart';
import 'date_time_parser.dart';
import 'task_priority.dart';
import 'task_schedule_rule.dart';
import 'scheduling_policy.dart';
import 'missed_occurrence_policy.dart';
import 'task_workflow.dart';
import 'family_task_completion_mode.dart';
import 'planning_policy.dart';

export 'task_priority.dart';
export 'task_schedule_rule.dart';
export 'scheduling_policy.dart';
export 'missed_occurrence_policy.dart';
export 'task_workflow.dart';
export 'family_task_completion_mode.dart';
export 'planning_policy.dart';

/// Result of a task update operation.
typedef TaskModification = ({
  TaskSchedule newTask,
  Map<String, dynamic> changes,
});

/// Represents a single task in the todo list.
class TaskSchedule {
  static String generateId() => 'S-${const Uuid().v4()}';

  /// Unique identifier for the task.
  final String id;

  /// The title of the task.
  final String title;

  /// Detailed description of the task.
  final String description;

  /// The schedule rules associated with this task.
  final List<TaskScheduleRule> schedules;

  /// Legacy getter for schedulingPolicy
  SchedulingPolicy get schedulingPolicy {
    if (schedules.isEmpty) return const FixedCalendarPolicy();
    return schedules.first.schedulingPolicy;
  }

  /// Legacy getter for missedOccurrencePolicy
  MissedOccurrencePolicy get missedOccurrencePolicy {
    if (schedules.isEmpty) return const MissedOccurrencePolicy.stack();
    return schedules.first.missedOccurrencePolicy;
  }

  /// Legacy getter for missedPolicy
  MissedPolicy get missedPolicy {
    if (schedules.isEmpty) return MissedPolicy.stack;
    return schedules.first.missedOccurrencePolicy.policy;
  }

  /// The index of the currently active occurrence time in [dailyTimes].
  final int activeOccurrenceIndex;

  /// The estimated effort for the task (optional).
  final Duration? estimatedDuration;

  /// Whether this task represents a master/template recurring schedule.
  final bool isMaster;

  /// The date up to which stack occurrences have been spawned.
  final CivilDay? lastSpawnedDate;

  /// If this task is a spawned occurrence of a master task, this is the parent task's ID.
  final String? parentTaskId;

  /// Whether this task is shared with the family.
  final bool isFamily;

  /// Completion mode for family tasks (anyone vs individual).
  final FamilyCompletionMode familyCompletionMode;

  /// The priority of the task.
  final TaskPriority priority;

  /// The cycle this task is scheduled for (null if in backlog).
  final String? cycleId;

  /// Map of user IDs to starring preference (true if starred).
  final Map<String, bool> preferredBy;

  /// The ID of the user assigned to this task (null if unassigned).
  final String? assignedUserId;

  /// Optional URL to open when interacting with this task (e.g. for app integrations like Duolingo).
  final String? appLaunchUrl;

  /// Optional workflow type (e.g. 'mealWorkflow').
  final String? workflowType;

  /// Optional configuration for meal planning workflow.
  final MealWorkflowConfig? mealWorkflowConfig;

  /// Whether this task should be skipped if daily capacity is exceeded.
  final bool skipIfNoCapacity;

  /// Explicit planner policy when a day is overbooked. When `null`, inferred
  /// from [skipIfNoCapacity] and [priority] via [effectiveOverbookPolicy].
  final OverbookPolicy? overbookPolicy;

  /// Explicit time-of-day flexibility for [DayPlanSolver]. When `null`,
  /// inferred from the task's availability window vs. estimated duration via
  /// [effectiveTimeFlexibility].
  final TimeFlexibility? timeFlexibility;

  /// Whether this document has pending local writes that have not yet synced to Firestore server.
  final bool hasPendingWrites;

  /// Whether this document was retrieved from local offline cache.
  final bool isFromCache;

  /// Timestamp of the last update for sync conflict resolution.
  final DateTime updatedAt;

  /// Optional label IDs associated with this task.
  final List<String> labelIds;

  /// Resolved overbooking behavior for [DayPlanSolver].
  OverbookPolicy get effectiveOverbookPolicy {
    if (overbookPolicy != null) return overbookPolicy!;
    if (skipIfNoCapacity) return OverbookPolicy.skip;
    if (priority == TaskPriority.high) return OverbookPolicy.mustDo;
    return OverbookPolicy.punt;
  }

  /// Resolved time-of-day flexibility for [DayPlanSolver].
  TimeFlexibility get effectiveTimeFlexibility {
    if (timeFlexibility != null) return timeFlexibility!;
    if (schedules.isEmpty) return TimeFlexibility.windowed;
    final idx =
        activeOccurrenceIndex >= 0 && activeOccurrenceIndex < schedules.length
            ? activeOccurrenceIndex
            : 0;
    final rule = schedules[idx];
    final startMin = rule.startRelativeTime.dayOffset * 1440 +
        rule.startRelativeTime.hour * 60 +
        rule.startRelativeTime.minute;
    final dueMin = rule.dueRelativeTime.dayOffset * 1440 +
        rule.dueRelativeTime.hour * 60 +
        rule.dueRelativeTime.minute;
    final windowMinutes = dueMin - startMin;
    final durationMinutes = estimatedDuration?.inMinutes ?? 30;
    if (windowMinutes >= 0 && windowMinutes <= durationMinutes) {
      return TimeFlexibility.pinned;
    }
    return TimeFlexibility.windowed;
  }

  int get futureInstancesCount {
    if (schedules.isEmpty) {
      return 1;
    }
    int maxCount = 1;
    for (final schedule in schedules) {
      final count = schedule.futureInstancesCount;
      if (count > maxCount) {
        maxCount = count;
      }
    }
    return maxCount;
  }

  TaskSchedule({
    required String id,
    required String title,
    required String description,
    List<TaskScheduleRule>? schedules,
    this.activeOccurrenceIndex = 0,
    this.estimatedDuration,
    this.isMaster = false,
    this.lastSpawnedDate,
    this.parentTaskId,
    this.isFamily = false,
    this.familyCompletionMode = FamilyCompletionMode.anyone,
    this.priority = TaskPriority.medium,
    this.cycleId,
    this.preferredBy = const {},
    this.assignedUserId,
    this.appLaunchUrl,
    this.workflowType,
    this.mealWorkflowConfig,
    SchedulingPolicy? schedulingPolicy,
    MissedOccurrencePolicy? missedOccurrencePolicy,
    MissedPolicy? missedPolicy,
    this.skipIfNoCapacity = false,
    this.overbookPolicy,
    this.timeFlexibility,
    this.hasPendingWrites = false,
    this.isFromCache = false,
    DateTime? updatedAt,
    this.labelIds = const [],
  })  : id = id.startsWith('S-') ? id : 'S-$id',
        title = title.trim(),
        description = description.trim(),
        updatedAt = (updatedAt ?? DateTime.now()).toUtc(),
        schedules = _normalizeSchedules(
          schedules ?? const [],
          id.startsWith('S-') ? id : 'S-$id',
          schedulingPolicy: schedulingPolicy,
          missedOccurrencePolicy: missedOccurrencePolicy,
          missedPolicy: missedPolicy,
        );

  static List<TaskScheduleRule> _normalizeSchedules(
    List<TaskScheduleRule> schedules,
    String scheduleId, {
    SchedulingPolicy? schedulingPolicy,
    MissedOccurrencePolicy? missedOccurrencePolicy,
    MissedPolicy? missedPolicy,
  }) {
    return schedules.map((s) {
      final sPolicy = schedulingPolicy ?? s.schedulingPolicy;
      final mPolicy = missedOccurrencePolicy ??
          (missedPolicy != null &&
                  s.missedOccurrencePolicy.policy != missedPolicy
              ? (missedPolicy == MissedPolicy.autoDismiss
                  ? const MissedOccurrencePolicy.autoDismiss(
                      gracePeriod: Duration(days: 1),
                    )
                  : MissedOccurrencePolicy(policy: missedPolicy))
              : s.missedOccurrencePolicy);
      return s.copyWithTiming(
        id: s.id.startsWith('R-') ? s.id : TaskScheduleRule.generateId(),
        scheduleId: scheduleId,
        schedulingPolicy: sPolicy,
        missedOccurrencePolicy: mPolicy,
      );
    }).toList();
  }

  /// The starting day of this occurrence.
  CivilDay get startDate {
    if (schedules.isEmpty) {
      return CivilDay.fromDateTime(DateTime.now());
    }
    final index =
        activeOccurrenceIndex >= 0 && activeOccurrenceIndex < schedules.length
            ? activeOccurrenceIndex
            : 0;
    final currentSchedule = schedules[index];
    final startDateTime = currentSchedule.startRelativeTime.referenceTo(
      currentSchedule.scheduledDate,
    );
    return CivilDay.fromDateTime(startDateTime);
  }

  factory TaskSchedule.fromMap(
    Map<String, dynamic> data, {
    String? id,
    bool hasPendingWrites = false,
    bool isFromCache = false,
  }) {
    final resolvedId = id ?? data['id'] as String? ?? TaskSchedule.generateId();
    final schedulesRaw = data['schedules'] as List<dynamic>? ?? [];
    final schedules = schedulesRaw
        .map(
          (item) =>
              TaskScheduleRule.fromJson(Map<String, dynamic>.from(item as Map)),
        )
        .toList();

    final isMaster = data['isMaster'] as bool? ?? false;
    final lastSpawnedDateRaw = data['lastSpawnedDate'] as Map?;
    final lastSpawnedDate = lastSpawnedDateRaw != null
        ? CivilDay.fromJson(Map<String, dynamic>.from(lastSpawnedDateRaw))
        : null;
    final parentTaskId = data['parentTaskId'] as String?;
    final isFamily = data['isFamily'] as bool? ?? false;
    final familyCompletionModeStr = data['familyCompletionMode'] as String?;
    final familyCompletionMode = FamilyCompletionMode.fromString(
      familyCompletionModeStr,
    );
    final priorityStr = data['priority'] as String? ?? 'medium';
    final priority = TaskPriority.values.firstWhere(
      (e) => e.name == priorityStr,
      orElse: () => TaskPriority.medium,
    );
    final cycleId = data['cycleId'] as String?;
    final preferredByRaw = data['preferredBy'] as Map? ?? {};
    final preferredBy = Map<String, dynamic>.from(preferredByRaw)
        .map((k, v) => MapEntry(k.toString(), v == true));
    final assignedUserId = data['assignedUserId'] as String?;
    final appLaunchUrl = data['appLaunchUrl'] as String?;
    final skipIfNoCapacity = data['skipIfNoCapacity'] as bool? ?? false;

    final updatedAt = parseFlexibleDateTime(data['updatedAt']) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

    final workflowType = data['workflowType'] as String?;
    final mealWorkflowConfig = data['mealWorkflowConfig'] != null
        ? MealWorkflowConfig.fromJson(
            Map<String, dynamic>.from(data['mealWorkflowConfig'] as Map),
          )
        : null;

    final labelIdsRaw = data['labelIds'] as List<dynamic>? ?? [];
    final labelIds = labelIdsRaw.map((e) => e.toString()).toList();
    final overbookPolicy = OverbookPolicy.tryParse(
      data['overbookPolicy'] as String?,
    );
    final timeFlexibility = TimeFlexibility.tryParse(
      data['timeFlexibility'] as String?,
    );

    return TaskSchedule(
      id: resolvedId,
      title: data['title'] as String? ?? 'Untitled',
      description: data['description'] as String? ?? '',
      schedules: schedules,
      activeOccurrenceIndex: data['activeOccurrenceIndex'] as int? ?? 0,
      estimatedDuration: data['estimatedDuration'] != null
          ? Duration(minutes: (data['estimatedDuration'] as num).toInt())
          : null,
      isMaster: isMaster,
      lastSpawnedDate: lastSpawnedDate,
      parentTaskId: parentTaskId,
      isFamily: isFamily,
      familyCompletionMode: familyCompletionMode,
      priority: priority,
      cycleId: cycleId,
      preferredBy: preferredBy,
      assignedUserId: assignedUserId,
      appLaunchUrl: appLaunchUrl,
      workflowType: workflowType,
      mealWorkflowConfig: mealWorkflowConfig,
      skipIfNoCapacity: skipIfNoCapacity,
      overbookPolicy: overbookPolicy,
      timeFlexibility: timeFlexibility,
      hasPendingWrites: hasPendingWrites,
      isFromCache: isFromCache,
      updatedAt: updatedAt,
      labelIds: labelIds,
    );
  }

  factory TaskSchedule.fromFirestore(dynamic snapshot, [dynamic options]) {
    final data = (snapshot as dynamic).data() as Map<String, dynamic>?;
    if (data == null) {
      throw Exception('Data is null for document ${snapshot.id}');
    }
    final metadata = (snapshot as dynamic).metadata;
    final hasPendingWrites = metadata?.hasPendingWrites as bool? ?? false;
    final isFromCache = metadata?.isFromCache as bool? ?? false;
    return TaskSchedule.fromMap(
      data,
      id: snapshot.id as String,
      hasPendingWrites: hasPendingWrites,
      isFromCache: isFromCache,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'title': title,
      'description': description,
      'schedules': schedules.map((s) => s.toJson()).toList(),
      'activeOccurrenceIndex': activeOccurrenceIndex,
      'estimatedDuration': estimatedDuration?.inMinutes,
      'isMaster': isMaster,
      if (lastSpawnedDate != null) 'lastSpawnedDate': lastSpawnedDate!.toJson(),
      if (parentTaskId != null) 'parentTaskId': parentTaskId,
      'isFamily': isFamily,
      'familyCompletionMode': familyCompletionMode.name,
      'priority': priority.name,
      if (cycleId != null) 'cycleId': cycleId,
      'preferredBy': preferredBy,
      if (assignedUserId != null) 'assignedUserId': assignedUserId,
      if (appLaunchUrl != null) 'appLaunchUrl': appLaunchUrl,
      if (workflowType != null) 'workflowType': workflowType,
      if (mealWorkflowConfig != null)
        'mealWorkflowConfig': mealWorkflowConfig!.toJson(),
      'futureInstancesCount': futureInstancesCount,
      'skipIfNoCapacity': skipIfNoCapacity,
      if (overbookPolicy != null) 'overbookPolicy': overbookPolicy!.toJson(),
      if (timeFlexibility != null) 'timeFlexibility': timeFlexibility!.toJson(),
      'updatedAt': updatedAt,
      'labelIds': labelIds,
    };
  }

  Map<String, dynamic> toFirestore() => toMap();

  TaskModification edit({
    required String newTitle,
    required String newDescription,
    required List<TaskScheduleRule> newSchedules,
    required Duration? newEstimatedDuration,
    required MissedPolicy newMissedPolicy,
    required bool newIsMaster,
    required CivilDay? newLastSpawnedDate,
    required bool newIsFamily,
    FamilyCompletionMode? newFamilyCompletionMode,
    required TaskPriority newPriority,
    String? newCycleId,
    Map<String, bool>? newPreferredBy,
    String? newAssignedUserId,
    String? newAppLaunchUrl,
    String? newWorkflowType,
    MealWorkflowConfig? newMealWorkflowConfig,
    SchedulingPolicy? newSchedulingPolicy,
    MissedOccurrencePolicy? newMissedOccurrencePolicy,
    bool? newSkipIfNoCapacity,
    OverbookPolicy? newOverbookPolicy,
    bool clearOverbookPolicy = false,
    TimeFlexibility? newTimeFlexibility,
    bool clearTimeFlexibility = false,
    List<String>? newLabelIds,
  }) {
    final resolvedSkip = newSkipIfNoCapacity ?? skipIfNoCapacity;
    final resolvedOverbookPolicy =
        clearOverbookPolicy ? null : (newOverbookPolicy ?? overbookPolicy);
    final resolvedTimeFlexibility =
        clearTimeFlexibility ? null : (newTimeFlexibility ?? timeFlexibility);
    final resolvedFamilyCompletionMode =
        newFamilyCompletionMode ?? familyCompletionMode;
    final resolvedSchedules = _normalizeSchedules(
      newSchedules,
      id,
      schedulingPolicy: newSchedulingPolicy,
      missedOccurrencePolicy: newMissedOccurrencePolicy,
      missedPolicy: newMissedPolicy,
    );

    final trimmedTitle = newTitle.trim();
    final trimmedDescription = newDescription.trim();

    final newTask = copyWith(
      title: trimmedTitle,
      description: trimmedDescription,
      schedules: resolvedSchedules,
      estimatedDuration: newEstimatedDuration,
      clearEstimatedDuration: newEstimatedDuration == null,
      isMaster: newIsMaster,
      lastSpawnedDate: newLastSpawnedDate,
      clearLastSpawnedDate: newLastSpawnedDate == null,
      isFamily: newIsFamily,
      familyCompletionMode: resolvedFamilyCompletionMode,
      priority: newPriority,
      cycleId: newCycleId,
      clearCycleId: newCycleId == null,
      preferredBy: newPreferredBy,
      assignedUserId: newAssignedUserId,
      clearAssignedUserId: newAssignedUserId == null,
      appLaunchUrl: newAppLaunchUrl,
      clearAppLaunchUrl: newAppLaunchUrl == null,
      workflowType: newWorkflowType,
      clearWorkflowType: newWorkflowType == null,
      mealWorkflowConfig: newMealWorkflowConfig,
      clearMealWorkflowConfig: newMealWorkflowConfig == null,
      skipIfNoCapacity: resolvedSkip,
      overbookPolicy: resolvedOverbookPolicy,
      clearOverbookPolicy: clearOverbookPolicy,
      timeFlexibility: resolvedTimeFlexibility,
      clearTimeFlexibility: clearTimeFlexibility,
      labelIds: newLabelIds,
    );

    final changes = <String, dynamic>{};
    if (trimmedTitle != title) {
      changes['title'] = trimmedTitle;
    }
    if (trimmedDescription != description) {
      changes['description'] = trimmedDescription;
    }

    final oldSchedulesJson =
        schedules.map((s) => s.toJson()).toList().toString();
    final newSchedulesJson =
        resolvedSchedules.map((s) => s.toJson()).toList().toString();
    if (oldSchedulesJson != newSchedulesJson) {
      changes['schedules'] = resolvedSchedules.map((s) => s.toJson()).toList();
      if (resolvedSchedules.isNotEmpty) {
        changes['schedulingPolicy'] =
            resolvedSchedules.first.schedulingPolicy.toJson();
        changes['missedOccurrencePolicy'] =
            resolvedSchedules.first.missedOccurrencePolicy.toJson();
        changes['missedPolicy'] =
            resolvedSchedules.first.missedOccurrencePolicy.policy.name;
      }
    }

    if (estimatedDuration != newEstimatedDuration) {
      changes['estimatedDuration'] = newEstimatedDuration?.inMinutes;
    }

    if (isMaster != newIsMaster) {
      changes['isMaster'] = newIsMaster;
    }

    if (lastSpawnedDate != newLastSpawnedDate) {
      changes['lastSpawnedDate'] = newLastSpawnedDate?.toJson();
    }

    if (isFamily != newIsFamily) {
      changes['isFamily'] = newIsFamily;
    }

    if (resolvedFamilyCompletionMode != familyCompletionMode) {
      changes['familyCompletionMode'] = resolvedFamilyCompletionMode.name;
    }

    if (priority != newPriority) {
      changes['priority'] = newPriority.name;
    }

    if (cycleId != newCycleId) {
      changes['cycleId'] = newCycleId;
    }

    final oldPrefStr = preferredBy.toString();
    final newPrefStr = (newPreferredBy ?? preferredBy).toString();
    if (oldPrefStr != newPrefStr) {
      changes['preferredBy'] = newPreferredBy ?? preferredBy;
    }

    if (assignedUserId != newAssignedUserId) {
      changes['assignedUserId'] = newAssignedUserId;
    }

    if (appLaunchUrl != newAppLaunchUrl) {
      changes['appLaunchUrl'] = newAppLaunchUrl;
    }

    if (newWorkflowType != workflowType) {
      changes['workflowType'] = newWorkflowType;
    }

    if (newMealWorkflowConfig != mealWorkflowConfig) {
      changes['mealWorkflowConfig'] = newMealWorkflowConfig?.toJson();
    }

    if (newTask.futureInstancesCount != futureInstancesCount) {
      changes['futureInstancesCount'] = newTask.futureInstancesCount;
    }

    if (resolvedSkip != skipIfNoCapacity) {
      changes['skipIfNoCapacity'] = resolvedSkip;
    }

    if (resolvedOverbookPolicy != overbookPolicy) {
      changes['overbookPolicy'] = resolvedOverbookPolicy?.toJson();
    }

    if (resolvedTimeFlexibility != timeFlexibility) {
      changes['timeFlexibility'] = resolvedTimeFlexibility?.toJson();
    }

    if (newLabelIds != null &&
        !const ListEquality<String>().equals(newLabelIds, labelIds)) {
      changes['labelIds'] = newLabelIds;
    }

    return (newTask: newTask, changes: changes);
  }

  TaskSchedule copyWith({
    String? title,
    String? description,
    List<TaskScheduleRule>? schedules,
    int? activeOccurrenceIndex,
    Duration? estimatedDuration,
    bool clearEstimatedDuration = false,
    MissedPolicy? missedPolicy,
    bool? isMaster,
    CivilDay? lastSpawnedDate,
    bool clearLastSpawnedDate = false,
    String? parentTaskId,
    bool? isFamily,
    FamilyCompletionMode? familyCompletionMode,
    TaskPriority? priority,
    String? cycleId,
    bool clearCycleId = false,
    Map<String, bool>? preferredBy,
    String? assignedUserId,
    bool clearAssignedUserId = false,
    String? appLaunchUrl,
    bool clearAppLaunchUrl = false,
    String? workflowType,
    bool clearWorkflowType = false,
    MealWorkflowConfig? mealWorkflowConfig,
    bool clearMealWorkflowConfig = false,
    SchedulingPolicy? schedulingPolicy,
    MissedOccurrencePolicy? missedOccurrencePolicy,
    bool? skipIfNoCapacity,
    OverbookPolicy? overbookPolicy,
    bool clearOverbookPolicy = false,
    TimeFlexibility? timeFlexibility,
    bool clearTimeFlexibility = false,
    bool? hasPendingWrites,
    bool? isFromCache,
    DateTime? updatedAt,
    List<String>? labelIds,
    bool clearLabelIds = false,
  }) {
    final resolvedSchedules = _normalizeSchedules(
      schedules ?? this.schedules,
      id,
      schedulingPolicy: schedulingPolicy,
      missedOccurrencePolicy: missedOccurrencePolicy,
      missedPolicy: missedPolicy,
    );

    return TaskSchedule(
      id: id,
      title: title ?? this.title,
      description: description ?? this.description,
      schedules: resolvedSchedules,
      activeOccurrenceIndex:
          activeOccurrenceIndex ?? this.activeOccurrenceIndex,
      estimatedDuration: clearEstimatedDuration
          ? null
          : (estimatedDuration ?? this.estimatedDuration),
      isMaster: isMaster ?? this.isMaster,
      lastSpawnedDate: clearLastSpawnedDate
          ? null
          : (lastSpawnedDate ?? this.lastSpawnedDate),
      parentTaskId: parentTaskId ?? this.parentTaskId,
      isFamily: isFamily ?? this.isFamily,
      familyCompletionMode: familyCompletionMode ?? this.familyCompletionMode,
      priority: priority ?? this.priority,
      cycleId: clearCycleId ? null : (cycleId ?? this.cycleId),
      preferredBy: preferredBy ?? this.preferredBy,
      assignedUserId:
          clearAssignedUserId ? null : (assignedUserId ?? this.assignedUserId),
      appLaunchUrl:
          clearAppLaunchUrl ? null : (appLaunchUrl ?? this.appLaunchUrl),
      workflowType:
          clearWorkflowType ? null : (workflowType ?? this.workflowType),
      mealWorkflowConfig: clearMealWorkflowConfig
          ? null
          : (mealWorkflowConfig ?? this.mealWorkflowConfig),
      skipIfNoCapacity: skipIfNoCapacity ?? this.skipIfNoCapacity,
      overbookPolicy:
          clearOverbookPolicy ? null : (overbookPolicy ?? this.overbookPolicy),
      timeFlexibility: clearTimeFlexibility
          ? null
          : (timeFlexibility ?? this.timeFlexibility),
      hasPendingWrites: hasPendingWrites ?? this.hasPendingWrites,
      isFromCache: isFromCache ?? this.isFromCache,
      updatedAt: updatedAt ?? this.updatedAt,
      labelIds: clearLabelIds ? const [] : (labelIds ?? this.labelIds),
    );
  }

  /// Checks if the task is overdue at [current] time.
  bool isOverdue(DateTime current) {
    if (schedules.isEmpty) return false;
    final index =
        activeOccurrenceIndex >= 0 && activeOccurrenceIndex < schedules.length
            ? activeOccurrenceIndex
            : 0;
    final currentSchedule = schedules[index];
    final dueDateTime = currentSchedule.dueRelativeTime.referenceTo(
      currentSchedule.scheduledDate,
    );
    return current.isAfter(dueDateTime);
  }
}
