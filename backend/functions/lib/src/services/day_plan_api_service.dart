import 'package:core/core.dart';

import '../interop/abstract_admin.dart';
import '../interop/node_interop.dart';

/// Structured result returned by [DayPlanApiService] methods.
class DayPlanApiResult {
  final bool success;
  final int statusCode;
  final String? error;
  final DayPlanTileSnapshot? snapshot;
  final Map<String, dynamic>? plan;
  final Map<String, dynamic>? proposal;
  final bool? applied;
  final int? appliedCount;
  final List<Map<String, dynamic>>? previousSnapshots;
  final String? instanceId;
  final bool? isFamily;
  final String? taskStatus;

  const DayPlanApiResult({
    required this.success,
    required this.statusCode,
    this.error,
    this.snapshot,
    this.plan,
    this.proposal,
    this.applied,
    this.appliedCount,
    this.previousSnapshots,
    this.instanceId,
    this.isFamily,
    this.taskStatus,
  });

  Map<String, dynamic> toJson() {
    return {
      'success': success,
      if (error != null) 'error': error,
      if (instanceId != null) 'instanceId': instanceId,
      if (isFamily != null) 'isFamily': isFamily,
      if (taskStatus != null) 'status': taskStatus,
      if (applied != null) 'applied': applied,
      if (appliedCount != null) 'appliedCount': appliedCount,
      if (proposal != null) 'proposal': proposal,
      if (previousSnapshots != null) 'previousSnapshots': previousSnapshots,
      if (snapshot != null) 'snapshot': snapshot!.toJson(),
      if (plan != null) 'plan': plan,
    };
  }
}

class _LoadedUserPlanContext {
  final UserSettings settings;
  final List<TaskInstance> allInstances;
  final Map<String, TaskSchedule> schedulesById;
  final List<PartnerHelpRequest> incomingHelpRequests;
  final String? familyId;
  final Map<String, dynamic> familyMembers;
  final String? defaultPartnerUserId;
  final String? defaultPartnerName;
  final int? storedTzOffsetMinutes;

  const _LoadedUserPlanContext({
    required this.settings,
    required this.allInstances,
    required this.schedulesById,
    required this.incomingHelpRequests,
    this.familyId,
    this.familyMembers = const {},
    this.defaultPartnerUserId,
    this.defaultPartnerName,
    this.storedTzOffsetMinutes,
  });
}

/// Pure-Dart backend service powering the direct-to-backend Wear OS Tile APIs
/// (`GET /dayPlan`, `POST /completeTask`, `POST /replanDay`) and future MCP
/// server tools using the shared `core/` [DayPlanSolver].
class DayPlanApiService {
  static const int minTzOffsetMinutes = -840;
  static const int maxTzOffsetMinutes = 840;
  static const int maxDelayMinutes = 1440;

  final FirestoreDatabase db;
  final DayPlanSolver solver;

  DayPlanApiService(
    this.db, {
    this.solver = const DayPlanSolver(),
  });

  /// Computes the caller's deterministic [DayPlanResult] and compact
  /// [DayPlanTileSnapshot] for [day] (defaulting to today in the resolved
  /// local timezone).
  Future<DayPlanApiResult> getDayPlan({
    required String callerUid,
    CivilDay? day,
    int? tzOffsetMinutes,
    int? nowMinuteOfDay,
    DateTime? now,
    int maxUpNext = 3,
  }) async {
    if (callerUid.trim().isEmpty) {
      return const DayPlanApiResult(
        success: false,
        statusCode: 401,
        error: 'Unauthorized: Valid user ID required.',
      );
    }

    final boundsError = _validateTimingBounds(
      tzOffsetMinutes: tzOffsetMinutes,
      nowMinuteOfDay: nowMinuteOfDay,
    );
    if (boundsError != null) {
      return DayPlanApiResult(
        success: false,
        statusCode: 400,
        error: boundsError,
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final context = await _loadUserContext(callerUid, now: effectiveNow);
    final timing = _resolveLocalTiming(
      now: effectiveNow,
      tzOffsetMinutes: tzOffsetMinutes ?? context.storedTzOffsetMinutes ?? 0,
      dayOverride: day,
      nowMinuteOverride: nowMinuteOfDay,
    );

    final prepared = _prepareInstancesForPlan(context.allInstances, callerUid);
    final plan = solver.planDay(
      day: timing.day,
      instances: prepared.attributable,
      schedulesById: context.schedulesById,
      settings: context.settings,
      lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
    );

    final snapshot = _buildTileSnapshot(
      plan: plan,
      context: context,
      callerUid: callerUid,
      generatedAt: timing.utcNow,
      nowMinuteOfDay: timing.nowMinuteOfDay,
      tzOffsetMinutes: timing.tzOffsetMinutes,
      maxUpNext: maxUpNext,
    );

    return DayPlanApiResult(
      success: true,
      statusCode: 200,
      snapshot: snapshot,
      plan: serializeDayPlanResult(plan),
    );
  }

  /// Computes a 7-day rolling overview using a single Firestore user-context
  /// load instead of repeating collection scans per day.
  Future<Map<String, dynamic>> getWeekOverview({
    required String callerUid,
    int? tzOffsetMinutes,
    DateTime? now,
    int dayCount = 7,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final context = await _loadUserContext(callerUid, now: effectiveNow);
    final timing = _resolveLocalTiming(
      now: effectiveNow,
      tzOffsetMinutes: tzOffsetMinutes ?? context.storedTzOffsetMinutes ?? 0,
    );
    final prepared = _prepareInstancesForPlan(context.allInstances, callerUid);
    final days = <Map<String, dynamic>>[];

    for (var offset = 0; offset < dayCount; offset++) {
      final target = timing.day.addDays(offset);
      final plan = solver.planDay(
        day: target,
        instances: prepared.attributable,
        schedulesById: context.schedulesById,
        settings: context.settings,
        lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
      );
      final snapshot = _buildTileSnapshot(
        plan: plan,
        context: context,
        callerUid: callerUid,
        generatedAt: timing.utcNow,
        nowMinuteOfDay: offset == 0 ? timing.nowMinuteOfDay : 0,
        tzOffsetMinutes: timing.tzOffsetMinutes,
      );
      days.add(snapshot.toJson());
    }

    return {
      'startDay': timing.day.toIso8601String(),
      'days': days,
    };
  }

  /// Transactionally marks a personal or family [TaskInstance] completed (or
  /// reopens it when [uncomplete] is `true`), returning the updated
  /// [DayPlanTileSnapshot] so thin Wear OS clients refresh in one round-trip.
  Future<DayPlanApiResult> completeTask({
    required String callerUid,
    required String instanceId,
    bool uncomplete = false,
    CivilDay? day,
    int? tzOffsetMinutes,
    int? nowMinuteOfDay,
    DateTime? now,
    String platform = 'wear_os',
  }) async {
    if (callerUid.trim().isEmpty) {
      return const DayPlanApiResult(
        success: false,
        statusCode: 401,
        error: 'Unauthorized: Valid user ID required.',
      );
    }

    final cleanInstanceId = instanceId.trim();
    if (cleanInstanceId.isEmpty) {
      return const DayPlanApiResult(
        success: false,
        statusCode: 400,
        error: 'Missing required field: instanceId.',
      );
    }

    final boundsError = _validateTimingBounds(
      tzOffsetMinutes: tzOffsetMinutes,
      nowMinuteOfDay: nowMinuteOfDay,
    );
    if (boundsError != null) {
      return DayPlanApiResult(
        success: false,
        statusCode: 400,
        error: boundsError,
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final familyContext = await _resolveCallerFamily(callerUid);
    final personalRef = db
        .collection('users')
        .doc(callerUid)
        .collection('instances')
        .doc(cleanInstanceId);
    final familyRef = familyContext.familyId != null
        ? db
            .collection('families')
            .doc(familyContext.familyId!)
            .collection('instances')
            .doc(cleanInstanceId)
        : null;

    final txOutcome = await db.runTransaction<DayPlanApiResult>((tx) async {
      DocumentReference? targetRef;
      DocumentSnapshot? targetSnap;
      var isFamily = false;

      final personalSnap = await tx.get(personalRef);
      if (personalSnap.exists && personalSnap.data() != null) {
        targetRef = personalRef;
        targetSnap = personalSnap;
        isFamily = false;
      } else if (familyRef != null) {
        final famSnap = await tx.get(familyRef);
        if (famSnap.exists && famSnap.data() != null) {
          targetRef = familyRef;
          targetSnap = famSnap;
          isFamily = true;
        }
      }

      if (targetRef == null ||
          targetSnap == null ||
          targetSnap.data() == null) {
        return const DayPlanApiResult(
          success: false,
          statusCode: 404,
          error: 'Task instance not found.',
        );
      }

      final rawData = Map<String, dynamic>.from(targetSnap.data()!);
      rawData['id'] ??= targetSnap.id;
      rawData['isFamily'] = isFamily;
      final existing = TaskInstance.fromMap(rawData, id: targetSnap.id);

      if (isFamily &&
          existing.assignedUserId != null &&
          existing.assignedUserId!.isNotEmpty &&
          existing.assignedUserId != callerUid) {
        return const DayPlanApiResult(
          success: false,
          statusCode: 403,
          error:
              'Forbidden: Cannot modify a family task assigned to another member.',
        );
      }

      final TaskInstance updated;
      if (isFamily &&
          existing.familyCompletionMode == FamilyCompletionMode.individual) {
        final alreadyCompletedByCaller =
            existing.completedByUserIds.contains(callerUid);
        // Idempotent retry: preserve existing completion timestamps if already in desired state.
        if (!uncomplete && alreadyCompletedByCaller) {
          return DayPlanApiResult(
            success: true,
            statusCode: 200,
            instanceId: existing.id,
            isFamily: isFamily,
            taskStatus: existing.status.name,
          );
        }
        if (uncomplete &&
            !alreadyCompletedByCaller &&
            existing.status == TaskStatus.pending) {
          return DayPlanApiResult(
            success: true,
            statusCode: 200,
            instanceId: existing.id,
            isFamily: isFamily,
            taskStatus: existing.status.name,
          );
        }

        final updatedCompleters =
            List<String>.from(existing.completedByUserIds);
        if (uncomplete) {
          updatedCompleters.remove(callerUid);
        } else if (!updatedCompleters.contains(callerUid)) {
          updatedCompleters.add(callerUid);
        }

        // Match UnifiedTaskRepository.completeTaskInstance: if assigned specifically
        // to the caller, completing marks the instance complete; otherwise require
        // every family member in completedByUserIds.
        final bool allCompleted;
        if (existing.assignedUserId != null &&
            existing.assignedUserId!.isNotEmpty) {
          allCompleted = updatedCompleters.contains(existing.assignedUserId);
        } else {
          final memberIds = familyContext.members.keys.toSet();
          allCompleted = memberIds.isNotEmpty &&
              memberIds.every(updatedCompleters.contains);
        }

        updated = existing.copyWith(
          isFamily: true,
          completedByUserIds: updatedCompleters,
          status: allCompleted ? TaskStatus.completed : TaskStatus.pending,
          completedByUserId: allCompleted ? callerUid : null,
          clearCompletedByUserId: !allCompleted,
          completedAt: allCompleted ? effectiveNow : null,
          clearCompletedAt: !allCompleted,
          statusReason: uncomplete
              ? InstanceStatusReason.userModified.value
              : (allCompleted
                  ? InstanceStatusReason.userCompleted.value
                  : null),
          clearStatusReason: !uncomplete && !allCompleted,
          lastModifiedByUserId: callerUid,
          lastModifiedByPlatform: platform,
          updatedAt: effectiveNow,
        );
      } else if (uncomplete) {
        if (existing.status == TaskStatus.pending) {
          return DayPlanApiResult(
            success: true,
            statusCode: 200,
            instanceId: existing.id,
            isFamily: isFamily,
            taskStatus: existing.status.name,
          );
        }
        updated = existing.copyWith(
          isFamily: isFamily,
          status: TaskStatus.pending,
          clearCompletedAt: true,
          clearCompletedByUserId: true,
          statusReason: InstanceStatusReason.userModified.value,
          lastModifiedByUserId: callerUid,
          lastModifiedByPlatform: platform,
          updatedAt: effectiveNow,
        );
      } else {
        if (existing.status == TaskStatus.completed) {
          // Idempotent retry: preserve original completedAt / completedByUserId.
          return DayPlanApiResult(
            success: true,
            statusCode: 200,
            instanceId: existing.id,
            isFamily: isFamily,
            taskStatus: existing.status.name,
          );
        }
        updated = existing.copyWith(
          isFamily: isFamily,
          status: TaskStatus.completed,
          completedAt: effectiveNow,
          completedByUserId: callerUid,
          statusReason: InstanceStatusReason.userCompleted.value,
          lastModifiedByUserId: callerUid,
          lastModifiedByPlatform: platform,
          updatedAt: effectiveNow,
        );
      }

      tx.set(targetRef, updated.toFirestore());
      return DayPlanApiResult(
        success: true,
        statusCode: 200,
        instanceId: updated.id,
        isFamily: isFamily,
        taskStatus: updated.status.name,
      );
    });

    if (!txOutcome.success) {
      return txOutcome;
    }

    final refreshed = await getDayPlan(
      callerUid: callerUid,
      day: day,
      tzOffsetMinutes: tzOffsetMinutes,
      nowMinuteOfDay: nowMinuteOfDay,
      now: effectiveNow,
    );

    return DayPlanApiResult(
      success: true,
      statusCode: 200,
      instanceId: txOutcome.instanceId,
      isFamily: txOutcome.isFamily,
      taskStatus: txOutcome.taskStatus,
      snapshot: refreshed.snapshot,
      plan: refreshed.plan,
    );
  }

  /// Computes a confirm-first live replan ("I'm Running Behind") via
  /// [DayPlanSolver.replanFromNow].
  ///
  /// By default (`apply == false`), no Firestore documents are mutated and the
  /// full proposed diff + preview snapshot are returned for user confirmation.
  /// When `apply == true`, selected actionable changes (`shift`, `borrowFun`,
  /// `punt`, `skip` — never informational `overbookedConflict`) are applied
  /// transactionally with JSON-safe pre-mutation [previousSnapshots] returned
  /// for Undo.
  Future<DayPlanApiResult> replanDay({
    required String callerUid,
    CivilDay? day,
    int delayMinutes = 0,
    int? busyUntilMinute,
    bool clearNonEssentials = false,
    bool apply = false,
    List<String>? selectedChangeIds,
    int? tzOffsetMinutes,
    int? nowMinuteOfDay,
    DateTime? now,
    String platform = 'wear_os',
  }) async {
    if (callerUid.trim().isEmpty) {
      return const DayPlanApiResult(
        success: false,
        statusCode: 401,
        error: 'Unauthorized: Valid user ID required.',
      );
    }

    if (delayMinutes < 0 || delayMinutes > maxDelayMinutes) {
      return const DayPlanApiResult(
        success: false,
        statusCode: 400,
        error: 'delayMinutes must be between 0 and $maxDelayMinutes.',
      );
    }

    if (busyUntilMinute != null &&
        (busyUntilMinute < 0 || busyUntilMinute > 1440)) {
      return const DayPlanApiResult(
        success: false,
        statusCode: 400,
        error: 'busyUntilMinute must be between 0 and 1440.',
      );
    }

    final boundsError = _validateTimingBounds(
      tzOffsetMinutes: tzOffsetMinutes,
      nowMinuteOfDay: nowMinuteOfDay,
    );
    if (boundsError != null) {
      return DayPlanApiResult(
        success: false,
        statusCode: 400,
        error: boundsError,
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final context = await _loadUserContext(callerUid, now: effectiveNow);
    final timing = _resolveLocalTiming(
      now: effectiveNow,
      tzOffsetMinutes: tzOffsetMinutes ?? context.storedTzOffsetMinutes ?? 0,
      dayOverride: day,
      nowMinuteOverride: nowMinuteOfDay,
    );

    final prepared = _prepareInstancesForPlan(context.allInstances, callerUid);

    final baseline = solver.planDay(
      day: timing.day,
      instances: prepared.attributable,
      schedulesById: context.schedulesById,
      settings: context.settings,
      lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
    );

    final baselineStarts = <String, int>{
      for (final slot in baseline.slots)
        if (!slot.isPinned) slot.instance.id: slot.startMinute,
    };

    final effectiveStart = busyUntilMinute != null
        ? busyUntilMinute.clamp(timing.nowMinuteOfDay, 1440)
        : (timing.nowMinuteOfDay + delayMinutes).clamp(0, 1440);

    final replanned = solver.replanFromNow(
      day: timing.day,
      nowMinuteOfDay: effectiveStart,
      delayMinutes: 0,
      instances: prepared.attributable,
      schedulesById: context.schedulesById,
      settings: context.settings,
      lastCompletionByScheduleId: prepared.lastCompletionByScheduleId,
      clearNonEssentials: clearNonEssentials,
      baselineStartMinuteByInstanceId: baselineStarts,
    );

    final serializedProposal = serializeProposal(replanned.proposal);

    if (!apply) {
      final previewSnapshot = _buildTileSnapshot(
        plan: replanned,
        context: context,
        callerUid: callerUid,
        generatedAt: timing.utcNow,
        nowMinuteOfDay: timing.nowMinuteOfDay,
        tzOffsetMinutes: timing.tzOffsetMinutes,
      );
      return DayPlanApiResult(
        success: true,
        statusCode: 200,
        applied: false,
        appliedCount: 0,
        proposal: serializedProposal,
        snapshot: previewSnapshot,
        plan: serializeDayPlanResult(replanned),
      );
    }

    final selectionSet = selectedChangeIds?.map((e) => e.trim()).toSet();
    final actionableChanges = <DayPlanChange>[];
    final seenInstanceIds = <String>{};

    for (final change in replanned.proposal.changes) {
      if (change.type == DayPlanChangeType.overbookedConflict) continue;
      if (selectionSet != null &&
          !selectionSet.contains(change.id) &&
          !selectionSet.contains(change.instance.id)) {
        continue;
      }
      if (!seenInstanceIds.add(change.instance.id)) continue;
      actionableChanges.add(change);
    }

    if (actionableChanges.isEmpty) {
      final refreshed = await getDayPlan(
        callerUid: callerUid,
        day: timing.day,
        tzOffsetMinutes: timing.tzOffsetMinutes,
        nowMinuteOfDay: timing.nowMinuteOfDay,
        now: timing.utcNow,
      );
      return DayPlanApiResult(
        success: true,
        statusCode: 200,
        applied: true,
        appliedCount: 0,
        proposal: serializedProposal,
        previousSnapshots: const [],
        snapshot: refreshed.snapshot,
        plan: refreshed.plan,
      );
    }

    final previousSnapshots =
        await db.runTransaction<List<Map<String, dynamic>>>(
      (tx) async {
        // Firestore transactions require all reads before any writes.
        final loaded = <({
          DayPlanChange change,
          DocumentReference ref,
          TaskInstance current,
          bool isFamily,
        })>[];

        for (final change in actionableChanges) {
          final isFamily = change.instance.isFamily && context.familyId != null;
          final ref = isFamily
              ? db
                  .collection('families')
                  .doc(context.familyId!)
                  .collection('instances')
                  .doc(change.instance.id)
              : db
                  .collection('users')
                  .doc(callerUid)
                  .collection('instances')
                  .doc(change.instance.id);

          final snap = await tx.get(ref);
          if (!snap.exists || snap.data() == null) continue;

          final raw = Map<String, dynamic>.from(snap.data()!);
          raw['id'] ??= snap.id;
          raw['isFamily'] = isFamily;
          final current = TaskInstance.fromMap(raw, id: snap.id);

          // Never overwrite tasks that were completed/skipped concurrently.
          if (current.status != TaskStatus.pending ||
              current.isCompletedForUser(callerUid)) {
            continue;
          }

          // Guard family task permissions inside transaction.
          if (isFamily) {
            if (current.assignedUserId != null &&
                current.assignedUserId!.isNotEmpty &&
                current.assignedUserId != callerUid) {
              continue;
            }
            // Do not mutate shared per-member individual family instances on
            // one member's replan so other members' plans are unaffected.
            if (current.familyCompletionMode ==
                    FamilyCompletionMode.individual &&
                (current.assignedUserId == null ||
                    current.assignedUserId!.isEmpty)) {
              continue;
            }
          }

          loaded.add((
            change: change,
            ref: ref,
            current: current,
            isFamily: isFamily,
          ));
        }

        final snapshots = <Map<String, dynamic>>[];

        for (final entry in loaded) {
          final change = entry.change;
          final current = entry.current;
          TaskInstance? updated;

          switch (change.type) {
            case DayPlanChangeType.punt:
              final targetDay = change.targetDay;
              if (targetDay == null) continue;
              updated = current.copyWith(
                isFamily: entry.isFamily,
                scheduledDate: targetDay,
                originalScheduledDate:
                    current.originalScheduledDate ?? current.scheduledDate,
                plannedStartMinute: change.proposedStartMinute,
                plannedEndMinute: change.proposedEndMinute,
                clearPlannedStartMinute: change.proposedStartMinute == null,
                clearPlannedEndMinute: change.proposedEndMinute == null,
                statusReason: InstanceStatusReason.userPunted.value,
                lastModifiedByUserId: callerUid,
                lastModifiedByPlatform: platform,
                updatedAt: effectiveNow,
              );
              break;

            case DayPlanChangeType.skip:
              updated = current.copyWith(
                isFamily: entry.isFamily,
                status: TaskStatus.skipped,
                statusReason: InstanceStatusReason.schedulerCapacityLimit.value,
                lastModifiedByUserId: callerUid,
                lastModifiedByPlatform: platform,
                updatedAt: effectiveNow,
              );
              break;

            case DayPlanChangeType.borrowFun:
            case DayPlanChangeType.shift:
              if (change.proposedStartMinute == null ||
                  change.proposedEndMinute == null) {
                continue;
              }
              updated = current.copyWith(
                isFamily: entry.isFamily,
                plannedStartMinute: change.proposedStartMinute,
                plannedEndMinute: change.proposedEndMinute,
                statusReason: InstanceStatusReason.userModified.value,
                lastModifiedByUserId: callerUid,
                lastModifiedByPlatform: platform,
                updatedAt: effectiveNow,
              );
              break;

            case DayPlanChangeType.overbookedConflict:
              continue;
          }

          final prevMap = current.toFirestore();
          prevMap['id'] = current.id;
          snapshots.add(
            Map<String, dynamic>.from(_toJsonSafe(prevMap) as Map),
          );
          tx.set(entry.ref, updated.toFirestore());
        }

        return snapshots;
      },
    );

    final refreshed = await getDayPlan(
      callerUid: callerUid,
      day: timing.day,
      tzOffsetMinutes: timing.tzOffsetMinutes,
      nowMinuteOfDay: timing.nowMinuteOfDay,
      now: effectiveNow,
    );

    return DayPlanApiResult(
      success: true,
      statusCode: 200,
      applied: true,
      appliedCount: previousSnapshots.length,
      proposal: serializedProposal,
      previousSnapshots: previousSnapshots,
      snapshot: refreshed.snapshot,
      plan: refreshed.plan,
    );
  }

  static String? _validateTimingBounds({
    int? tzOffsetMinutes,
    int? nowMinuteOfDay,
  }) {
    if (tzOffsetMinutes != null &&
        (tzOffsetMinutes < minTzOffsetMinutes ||
            tzOffsetMinutes > maxTzOffsetMinutes)) {
      return 'tzOffsetMinutes must be between $minTzOffsetMinutes and $maxTzOffsetMinutes.';
    }
    if (nowMinuteOfDay != null &&
        (nowMinuteOfDay < 0 || nowMinuteOfDay > 1440)) {
      return 'nowMinuteOfDay must be between 0 and 1440.';
    }
    return null;
  }

  /// Recursively converts raw Dart [DateTime] values into UTC ISO-8601 strings
  /// so payloads are strictly safe for `jsonEncode` in `JsHttpResponse.json()`.
  static dynamic _toJsonSafe(dynamic value) {
    if (value is DateTime) {
      return value.toUtc().toIso8601String();
    }
    if (value is Map) {
      return value.map(
        (key, val) => MapEntry(key.toString(), _toJsonSafe(val)),
      );
    }
    if (value is List) {
      return value.map(_toJsonSafe).toList();
    }
    return value;
  }

  Future<
      ({
        String? familyId,
        Map<String, dynamic> members,
        int? tzOffsetMinutes,
      })> _resolveCallerFamily(String callerUid) async {
    final userDoc = await db.collection('users').doc(callerUid).get();
    final userData = userDoc.exists ? (userDoc.data() ?? const {}) : const {};
    final rawTz = userData['timeZoneOffsetMinutes'];
    final storedTz = rawTz is num ? rawTz.toInt() : null;
    final rawFamilyId = (userData['familyId'] as String?)?.trim();
    if (rawFamilyId == null || rawFamilyId.isEmpty) {
      return (
        familyId: null,
        members: const <String, dynamic>{},
        tzOffsetMinutes: storedTz,
      );
    }

    final familySnap = await db.collection('families').doc(rawFamilyId).get();
    if (!familySnap.exists || familySnap.data() == null) {
      return (
        familyId: null,
        members: const <String, dynamic>{},
        tzOffsetMinutes: storedTz,
      );
    }

    final familyData = familySnap.data()!;
    final rawMembers = familyData['members'];
    final members = rawMembers is Map
        ? Map<String, dynamic>.from(rawMembers)
        : const <String, dynamic>{};

    if (!members.containsKey(callerUid)) {
      return (
        familyId: null,
        members: const <String, dynamic>{},
        tzOffsetMinutes: storedTz,
      );
    }

    return (
      familyId: rawFamilyId,
      members: members,
      tzOffsetMinutes: storedTz,
    );
  }

  Future<_LoadedUserPlanContext> _loadUserContext(
    String callerUid, {
    required DateTime now,
  }) async {
    final familyInfo = await _resolveCallerFamily(callerUid);
    final userRef = db.collection('users').doc(callerUid);

    UserSettings settings = const UserSettings(hoursAvailable: 8.0);
    final settingsSnap =
        await userRef.collection('settings').doc('agile').get();
    if (settingsSnap.exists && settingsSnap.data() != null) {
      try {
        settings = UserSettings.fromJson(
          Map<String, dynamic>.from(settingsSnap.data()!),
          now: now,
        );
      } catch (e) {
        logWarn('Falling back to default UserSettings for $callerUid: $e');
      }
    }

    final schedulesById = <String, TaskSchedule>{};
    final allInstances = <TaskInstance>[];

    final personalTasksSnap = await userRef.collection('tasks').get();
    for (final doc in personalTasksSnap.docs) {
      final data = doc.data();
      if (data == null) continue;
      try {
        final copy = Map<String, dynamic>.from(data);
        copy['id'] ??= doc.id;
        final schedule = TaskSchedule.fromMap(copy, id: doc.id);
        schedulesById[schedule.id] = schedule;
      } catch (e) {
        logWarn('Skipping malformed personal schedule ${doc.id}: $e');
      }
    }

    final personalInstancesSnap = await userRef.collection('instances').get();
    for (final doc in personalInstancesSnap.docs) {
      final data = doc.data();
      if (data == null) continue;
      try {
        final copy = Map<String, dynamic>.from(data);
        copy['id'] ??= doc.id;
        allInstances.add(TaskInstance.fromMap(copy, id: doc.id));
      } catch (e) {
        logWarn('Skipping malformed personal instance ${doc.id}: $e');
      }
    }

    final incomingHelp = <PartnerHelpRequest>[];
    String? defaultPartnerUserId;
    String? defaultPartnerName;

    if (familyInfo.familyId != null) {
      final familyRef = db.collection('families').doc(familyInfo.familyId!);

      final familyTasksSnap = await familyRef.collection('tasks').get();
      for (final doc in familyTasksSnap.docs) {
        final data = doc.data();
        if (data == null) continue;
        try {
          final copy = Map<String, dynamic>.from(data);
          copy['id'] ??= doc.id;
          copy['isFamily'] = true;
          final schedule = TaskSchedule.fromMap(copy, id: doc.id);
          schedulesById[schedule.id] = schedule;
        } catch (e) {
          logWarn('Skipping malformed family schedule ${doc.id}: $e');
        }
      }

      final familyInstancesSnap = await familyRef.collection('instances').get();
      for (final doc in familyInstancesSnap.docs) {
        final data = doc.data();
        if (data == null) continue;
        try {
          final copy = Map<String, dynamic>.from(data);
          copy['id'] ??= doc.id;
          copy['isFamily'] = true;
          allInstances.add(TaskInstance.fromMap(copy, id: doc.id));
        } catch (e) {
          logWarn('Skipping malformed family instance ${doc.id}: $e');
        }
      }

      final helpSnap = await familyRef
          .collection('helpRequests')
          .where('targetUserId', '==', callerUid)
          .get();
      for (final doc in helpSnap.docs) {
        final data = doc.data();
        if (data == null) continue;
        try {
          final req = PartnerHelpRequest.fromMap(data, idOverride: doc.id);
          if (req.isPending) {
            incomingHelp.add(req);
          }
        } catch (e) {
          logWarn('Skipping malformed helpRequest ${doc.id}: $e');
        }
      }
      incomingHelp.sort((a, b) => b.createdAt.compareTo(a.createdAt));

      final otherMemberIds = familyInfo.members.keys
          .where((id) => id != callerUid)
          .toList()
        ..sort();
      if (otherMemberIds.isNotEmpty) {
        // Prefer another parent member when selecting the default partner.
        String chosenId = otherMemberIds.first;
        for (final id in otherMemberIds) {
          final member = familyInfo.members[id];
          if (member is Map && member['role'] == 'parent') {
            chosenId = id;
            break;
          }
        }
        defaultPartnerUserId = chosenId;
        defaultPartnerName = _memberDisplayName(
          familyInfo.members[chosenId],
          fallback: 'Partner',
        );
      }
    }

    return _LoadedUserPlanContext(
      settings: settings,
      allInstances: allInstances,
      schedulesById: schedulesById,
      incomingHelpRequests: incomingHelp,
      familyId: familyInfo.familyId,
      familyMembers: familyInfo.members,
      defaultPartnerUserId: defaultPartnerUserId,
      defaultPartnerName: defaultPartnerName,
      storedTzOffsetMinutes: familyInfo.tzOffsetMinutes,
    );
  }

  static ({
    DateTime utcNow,
    CivilDay day,
    int tzOffsetMinutes,
    int nowMinuteOfDay,
  }) _resolveLocalTiming({
    required DateTime now,
    required int tzOffsetMinutes,
    CivilDay? dayOverride,
    int? nowMinuteOverride,
  }) {
    final utcNow = now.toUtc();
    final safeTz =
        tzOffsetMinutes.clamp(minTzOffsetMinutes, maxTzOffsetMinutes);
    final localNow = utcNow.add(Duration(minutes: safeTz));
    final resolvedDay = dayOverride ??
        CivilDay(
          year: localNow.year,
          month: localNow.month,
          day: localNow.day,
        );
    final resolvedMinute =
        (nowMinuteOverride ?? (localNow.hour * 60 + localNow.minute))
            .clamp(0, 1440);
    return (
      utcNow: utcNow,
      day: resolvedDay,
      tzOffsetMinutes: safeTz,
      nowMinuteOfDay: resolvedMinute,
    );
  }

  static bool isInstanceAttributableToUser(
    TaskInstance instance,
    String callerUid,
  ) {
    if (!instance.isFamily) return true;
    if (instance.assignedUserId != null &&
        instance.assignedUserId!.isNotEmpty) {
      return instance.assignedUserId == callerUid;
    }
    if (instance.familyCompletionMode == FamilyCompletionMode.individual &&
        instance.completedByUserIds.contains(callerUid)) {
      return false;
    }
    return true;
  }

  static ({
    List<TaskInstance> attributable,
    Map<String, DateTime> lastCompletionByScheduleId,
  }) _prepareInstancesForPlan(List<TaskInstance> instances, String callerUid) {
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
      if (isInstanceAttributableToUser(inst, callerUid)) {
        attributable.add(inst);
      }
    }

    return (
      attributable: attributable,
      lastCompletionByScheduleId: lastCompletionByScheduleId,
    );
  }

  DayPlanTileSnapshot _buildTileSnapshot({
    required DayPlanResult plan,
    required _LoadedUserPlanContext context,
    required String callerUid,
    required DateTime generatedAt,
    required int nowMinuteOfDay,
    required int tzOffsetMinutes,
    int maxUpNext = 3,
  }) {
    var completedTodayCount = 0;
    var pendingTodayCount = 0;

    for (final inst in context.allInstances) {
      if (inst.scheduledDate != plan.day) continue;
      if (inst.isFamily &&
          inst.assignedUserId != null &&
          inst.assignedUserId!.isNotEmpty &&
          inst.assignedUserId != callerUid) {
        continue;
      }
      if (inst.isCompletedForUser(callerUid)) {
        completedTodayCount++;
      } else if (inst.status == TaskStatus.pending &&
          isInstanceAttributableToUser(inst, callerUid)) {
        pendingTodayCount++;
      }
    }

    final overbookPolicies = <String, OverbookPolicy>{
      for (final entry in context.schedulesById.entries)
        entry.key: entry.value.effectiveOverbookPolicy,
    };

    return DayPlanTileSnapshot.fromPlan(
      plan: plan,
      generatedAt: generatedAt,
      nowMinuteOfDay: nowMinuteOfDay,
      timezoneOffsetMinutes: tzOffsetMinutes,
      completedTodayCount: completedTodayCount,
      totalPendingTodayCount: pendingTodayCount,
      incomingHelpRequests: context.incomingHelpRequests,
      overbookPoliciesByScheduleId: overbookPolicies,
      familyId: context.familyId,
      defaultPartnerUserId: context.defaultPartnerUserId,
      defaultPartnerName: context.defaultPartnerName,
      maxUpNext: maxUpNext,
    );
  }

  static Map<String, dynamic> serializeDayPlanResult(DayPlanResult plan) {
    return {
      'day': plan.day.toIso8601String(),
      'totalOpenMinutes': plan.totalOpenMinutes,
      'usableBudgetMinutes': plan.usableBudgetMinutes,
      'completedMinutes': plan.completedMinutes,
      'plannedMinutes': plan.plannedMinutes,
      'borrowedFunMinutes': plan.borrowedFunMinutes,
      'budgetUsedMinutes': plan.budgetUsedMinutes,
      'freeMinutes': plan.freeMinutes,
      'isOverbooked': plan.isOverbooked,
      'blocks': plan.blocks
          .map(
            (span) => {
              'id': span.block.id,
              'label': span.block.label,
              'category': span.block.category.toJson(),
              'protection': span.block.protection.toJson(),
              'startMinute': span.startMinute,
              'endMinute': span.endMinute,
            },
          )
          .toList(),
      'slots': plan.slots
          .map(
            (slot) => {
              'instanceId': slot.instance.id,
              'scheduleId': slot.instance.scheduleId,
              'title': slot.instance.title,
              'isFamily': slot.instance.isFamily,
              'priority': slot.instance.priority.name,
              'startMinute': slot.startMinute,
              'endMinute': slot.endMinute,
              'durationMinutes': slot.durationMinutes,
              'isPinned': slot.isPinned,
              'overlapsHardBlock': slot.overlapsHardBlock,
              if (slot.borrowedSoftBlockLabel != null)
                'borrowedSoftBlockLabel': slot.borrowedSoftBlockLabel,
              'borrowedMinutes': slot.borrowedMinutes,
            },
          )
          .toList(),
      'proposal': serializeProposal(plan.proposal),
    };
  }

  static Map<String, dynamic> serializeProposal(DayPlanProposal proposal) {
    return {
      'day': proposal.day.toIso8601String(),
      'hasMajorChanges': proposal.hasMajorChanges,
      'hasAnyChanges': proposal.hasAnyChanges,
      'majorSignature': proposal.majorSignature,
      'counts': {
        'shift': proposal.shifts.length,
        'punt': proposal.punts.length,
        'skip': proposal.skips.length,
        'borrowFun': proposal.funBorrows.length,
        'conflict': proposal.conflicts.length,
      },
      'changes': proposal.changes
          .map(
            (c) => {
              'id': c.id,
              'type': c.type.name,
              'isMajor': c.isMajor,
              'instanceId': c.instance.id,
              'scheduleId': c.instance.scheduleId,
              'title': c.instance.title,
              'isFamily': c.instance.isFamily,
              'sourceDay': c.sourceDay.toIso8601String(),
              if (c.targetDay != null)
                'targetDay': c.targetDay!.toIso8601String(),
              if (c.previousStartMinute != null)
                'previousStartMinute': c.previousStartMinute,
              if (c.proposedStartMinute != null)
                'proposedStartMinute': c.proposedStartMinute,
              if (c.proposedEndMinute != null)
                'proposedEndMinute': c.proposedEndMinute,
              if (c.borrowedBlockLabel != null)
                'borrowedBlockLabel': c.borrowedBlockLabel,
              'borrowedMinutes': c.borrowedMinutes,
              'reason': c.reason,
            },
          )
          .toList(),
    };
  }

  static String _memberDisplayName(
    dynamic rawMember, {
    required String fallback,
  }) {
    if (rawMember is Map) {
      final displayName = (rawMember['displayName'] as String?)?.trim();
      if (displayName != null && displayName.isNotEmpty) return displayName;
      final email = (rawMember['email'] as String?)?.trim();
      if (email != null && email.isNotEmpty) return email;
    }
    return fallback;
  }
}
