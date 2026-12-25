import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_clock.dart';
import 'auth_repository.dart';
import 'civil_day.dart';
import 'day_plan_solver.dart';
import 'notification_service.dart';
import 'task_instance.dart';
import 'task_repository.dart';
import 'task_schedule.dart';
import 'user_settings.dart';
import 'user_settings_repository.dart';

/// Tracks the current local [CivilDay], updating automatically on midnight
/// rollover or [AppClock.timeNotifier] changes.
class CurrentCivilDayNotifier extends Notifier<CivilDay> {
  @override
  CivilDay build() {
    void checkRollover() {
      final today = CivilDay.fromDateTime(AppClock.now);
      if (today != state) {
        state = today;
      }
    }

    AppClock.timeNotifier.addListener(checkRollover);
    final timer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => checkRollover(),
    );
    ref.onDispose(() {
      AppClock.timeNotifier.removeListener(checkRollover);
      timer.cancel();
    });
    return CivilDay.fromDateTime(AppClock.now);
  }
}

final currentCivilDayProvider =
    NotifierProvider<CurrentCivilDayNotifier, CivilDay>(
      CurrentCivilDayNotifier.new,
    );

/// Tracks dismissed [DayPlanProposal.majorSignature] fingerprints per [CivilDay]
/// so a dismissed banner stays quiet until the underlying proposal actually changes.
class DismissedDayPlanSignaturesNotifier
    extends Notifier<Map<CivilDay, String>> {
  @override
  Map<CivilDay, String> build() => const {};

  void dismiss(CivilDay day, String signature) {
    if (signature.isEmpty) return;
    state = {...state, day: signature};
  }

  void clear(CivilDay day) {
    if (!state.containsKey(day)) return;
    final next = Map<CivilDay, String>.from(state)..remove(day);
    state = next;
  }
}

final dismissedDayPlanSignaturesProvider =
    NotifierProvider<DismissedDayPlanSignaturesNotifier, Map<CivilDay, String>>(
      DismissedDayPlanSignaturesNotifier.new,
    );

/// Computes whether [instance] should be included in [currentUserId]'s personal
/// day plan (excluding tasks explicitly assigned to another family member or
/// individual family tasks already completed by the current user).
bool isInstanceAttributableToUserForPlan(
  TaskInstance instance,
  String? currentUserId,
) {
  if (!instance.isFamily) return true;
  if (instance.assignedUserId != null && instance.assignedUserId!.isNotEmpty) {
    return currentUserId != null && instance.assignedUserId == currentUserId;
  }
  if (instance.familyCompletionMode == FamilyCompletionMode.individual &&
      currentUserId != null &&
      instance.completedByUserIds.contains(currentUserId)) {
    return false;
  }
  return true;
}

({
  List<TaskInstance> attributable,
  Map<String, DateTime> lastCompletionByScheduleId,
})
_prepareInstancesForPlan(List<TaskInstance> instances, String? currentUserId) {
  final attributable = <TaskInstance>[];
  final lastCompletionByScheduleId = <String, DateTime>{};

  for (final inst in instances) {
    if (inst.status == TaskStatus.completed) {
      final completedAt = inst.completedAt ?? inst.updatedAt;
      final existing = lastCompletionByScheduleId[inst.scheduleId];
      if (existing == null || completedAt.isAfter(existing)) {
        lastCompletionByScheduleId[inst.scheduleId] = completedAt;
      }
    }
    if (isInstanceAttributableToUserForPlan(inst, currentUserId)) {
      attributable.add(inst);
    }
  }

  return (
    attributable: attributable,
    lastCompletionByScheduleId: lastCompletionByScheduleId,
  );
}

/// Computes a deterministic [DayPlanResult] for [day] using pure-Dart
/// [DayPlanSolver] from live user settings, task schedules, and instances.
final dayPlanForDateProvider = Provider.family<DayPlanResult, CivilDay>((
  ref,
  day,
) {
  final settings =
      ref.watch(userSettingsProvider).value ??
      const UserSettings(hoursAvailable: 8.0);
  final instances = ref.watch(taskInstancesProvider).value ?? const [];
  final schedules = ref.watch(taskSchedulesProvider).value ?? const [];
  final currentUserId = ref.watch(authStateProvider).value?.uid;

  final scheduleMap = <String, TaskSchedule>{
    for (final s in schedules) s.id: s,
  };
  final prepared = _prepareInstancesForPlan(instances, currentUserId);

  return const DayPlanSolver().planDay(
    day: day,
    instances: prepared.attributable,
    schedulesById: scheduleMap,
    settings: settings,
    lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
  );
});

/// Convenience provider for today's deterministic [DayPlanResult],
/// automatically updating across midnight rollovers.
final todayDayPlanProvider = Provider<DayPlanResult>((ref) {
  final today = ref.watch(currentCivilDayProvider);
  return ref.watch(dayPlanForDateProvider(today));
});

/// Computes a confirm-first live replan ("I'm Running Behind") for [day],
/// comparing against the full-day baseline slots so pushed flexible tasks
/// surface explicit [DayPlanChangeType.shift] previews alongside any punts,
/// skips, soft-Fun borrows, or conflicts.
DayPlanResult computeRunningBehindPlan({
  required CivilDay day,
  required int nowMinuteOfDay,
  int delayMinutes = 0,
  int? busyUntilMinute,
  bool clearNonEssentials = false,
  required List<TaskInstance> instances,
  required Map<String, TaskSchedule> schedulesById,
  required UserSettings settings,
  String? currentUserId,
}) {
  final prepared = _prepareInstancesForPlan(instances, currentUserId);
  const solver = DayPlanSolver();

  final baseline = solver.planDay(
    day: day,
    instances: prepared.attributable,
    schedulesById: schedulesById,
    settings: settings,
    lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
  );

  final baselineStarts = <String, int>{
    for (final slot in baseline.slots)
      if (!slot.isPinned) slot.instance.id: slot.startMinute,
  };

  final effectiveNow = nowMinuteOfDay.clamp(0, 1440);
  final int effectiveStart;
  if (busyUntilMinute != null) {
    effectiveStart = busyUntilMinute.clamp(effectiveNow, 1440);
  } else {
    effectiveStart = (effectiveNow + delayMinutes).clamp(0, 1440);
  }

  return solver.replanFromNow(
    day: day,
    nowMinuteOfDay: effectiveStart,
    delayMinutes: 0,
    instances: prepared.attributable,
    schedulesById: schedulesById,
    settings: settings,
    lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
    clearNonEssentials: clearNonEssentials,
    baselineStartMinuteByInstanceId: baselineStarts,
  );
}

/// Applies confirmed [DayPlanChange] items from a [DayPlanProposal] to
/// [TaskRepository] and returns pre-mutation snapshots so the user can Undo.
abstract final class DayPlanApplier {
  /// Applies each actionable change in [changes] (ignoring read-only
  /// [DayPlanChangeType.overbookedConflict] items) and reschedules local
  /// notifications for every touched schedule when [notificationService] and
  /// [schedulesById] are provided.
  ///
  /// Returns the list of original [TaskInstance] snapshots prior to mutation so
  /// callers can cleanly offer a 1-tap Undo action.
  static Future<List<TaskInstance>> applyChanges({
    required TaskRepository repository,
    required List<DayPlanChange> changes,
    NotificationService? notificationService,
    Map<String, TaskSchedule>? schedulesById,
    String? userId,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? AppClock.now).toUtc();
    final previousSnapshots = <TaskInstance>[];
    final seenIds = <String>{};
    final touchedScheduleIds = <String>{};

    for (final change in changes) {
      final inst = change.instance;
      if (!seenIds.add(inst.id)) continue;

      TaskInstance? updated;
      switch (change.type) {
        case DayPlanChangeType.punt:
          final targetDay = change.targetDay;
          if (targetDay == null) continue;
          updated = inst.copyWith(
            scheduledDate: targetDay,
            originalScheduledDate:
                inst.originalScheduledDate ?? inst.scheduledDate,
            plannedStartMinute: change.proposedStartMinute,
            plannedEndMinute: change.proposedEndMinute,
            statusReason: InstanceStatusReason.userPunted.value,
            lastModifiedByUserId: userId,
            updatedAt: effectiveNow,
          );
          break;

        case DayPlanChangeType.skip:
          updated = inst.copyWith(
            status: TaskStatus.skipped,
            statusReason: InstanceStatusReason.schedulerCapacityLimit.value,
            lastModifiedByUserId: userId,
            updatedAt: effectiveNow,
          );
          break;

        case DayPlanChangeType.borrowFun:
        case DayPlanChangeType.shift:
          if (change.proposedStartMinute == null ||
              change.proposedEndMinute == null) {
            continue;
          }
          updated = inst.copyWith(
            plannedStartMinute: change.proposedStartMinute,
            plannedEndMinute: change.proposedEndMinute,
            statusReason: InstanceStatusReason.userModified.value,
            lastModifiedByUserId: userId,
            updatedAt: effectiveNow,
          );
          break;

        case DayPlanChangeType.overbookedConflict:
          // Informational conflict alert only; never auto-mutates.
          continue;
      }

      previousSnapshots.add(inst);
      touchedScheduleIds.add(inst.scheduleId);
      await repository.saveTaskInstance(updated);
    }

    await _resyncNotifications(
      notificationService: notificationService,
      schedulesById: schedulesById,
      scheduleIds: touchedScheduleIds,
    );

    return previousSnapshots;
  }

  /// Restores [previousSnapshots] returned by [applyChanges] and resyncs
  /// affected reminders when [notificationService] and [schedulesById] are
  /// provided.
  static Future<void> undoChanges({
    required TaskRepository repository,
    required List<TaskInstance> previousSnapshots,
    NotificationService? notificationService,
    Map<String, TaskSchedule>? schedulesById,
    String? userId,
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? AppClock.now).toUtc();
    final touchedScheduleIds = <String>{};
    for (final prev in previousSnapshots) {
      touchedScheduleIds.add(prev.scheduleId);
      await repository.saveTaskInstance(
        prev.copyWith(lastModifiedByUserId: userId, updatedAt: effectiveNow),
      );
    }

    await _resyncNotifications(
      notificationService: notificationService,
      schedulesById: schedulesById,
      scheduleIds: touchedScheduleIds,
    );
  }

  static Future<void> _resyncNotifications({
    required NotificationService? notificationService,
    required Map<String, TaskSchedule>? schedulesById,
    required Set<String> scheduleIds,
  }) async {
    if (notificationService == null ||
        schedulesById == null ||
        scheduleIds.isEmpty) {
      return;
    }
    for (final scheduleId in scheduleIds) {
      final schedule = schedulesById[scheduleId];
      if (schedule != null) {
        await notificationService.scheduleNotifications(schedule);
      }
    }
  }
}
