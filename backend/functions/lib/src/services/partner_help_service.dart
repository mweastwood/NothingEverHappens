import 'package:core/core.dart';

import '../interop/abstract_admin.dart';
import '../interop/node_interop.dart';

/// Result returned by [PartnerHelpService.requestHelp] and
/// [PartnerHelpService.respondHelp].
class PartnerHelpActionResult {
  final bool success;
  final int statusCode;
  final String? error;
  final PartnerHelpRequest? request;
  final int pushSentCount;
  final bool alreadyPending;

  const PartnerHelpActionResult({
    required this.success,
    required this.statusCode,
    this.error,
    this.request,
    this.pushSentCount = 0,
    this.alreadyPending = false,
  });

  Map<String, dynamic> toJson() {
    return {
      'success': success,
      if (error != null) 'error': error,
      if (request != null) 'request': request!.toMap(),
      'pushSentCount': pushSentCount,
      if (alreadyPending) 'alreadyPending': true,
    };
  }
}

/// Core backend service handling partner help requests, atomic transactional
/// task handoffs (both shared family instances and personal-task one-off
/// promotions), and high-priority FCM push delivery with stale-token pruning.
class PartnerHelpService {
  static const String partnerHelpChannelId = 'partner_help_channel';
  static const String partnerHelpCategoryId = 'partner_help_category';
  static const int maxNoteLength = 300;
  static const int maxEstimatedDurationMinutes = 1440;

  final FirestoreDatabase db;
  final MessagingService? messaging;
  final String Function()? idGenerator;

  PartnerHelpService(
    this.db, {
    this.messaging,
    this.idGenerator,
  });

  /// Creates a pending partner help request under
  /// `families/{familyId}/helpRequests/{requestId}` inside a Firestore
  /// transaction (preventing duplicate/competing pending requests and verifying
  /// authoritative instance ownership/state) and pushes a high-priority
  /// actionable FCM notification to [targetUserId]'s registered devices.
  Future<PartnerHelpActionResult> requestHelp({
    required String callerUid,
    required String familyId,
    required String instanceId,
    required String scheduleId,
    required String targetUserId,
    String? taskTitle,
    String? taskDescription,
    CivilDay? scheduledDate,
    int? estimatedDurationMinutes,
    bool? isFamilyTask,
    PartnerHelpReason reason = PartnerHelpReason.runningBehind,
    String? note,
    DateTime? now,
  }) async {
    if (familyId.trim().isEmpty ||
        instanceId.trim().isEmpty ||
        scheduleId.trim().isEmpty ||
        targetUserId.trim().isEmpty) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 400,
        error:
            'Missing required fields: familyId, instanceId, scheduleId, and targetUserId are required.',
      );
    }

    if (targetUserId == callerUid) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 400,
        error: 'Cannot request help from yourself.',
      );
    }

    final cleanNote =
        (note != null && note.trim().isNotEmpty) ? note.trim() : null;
    if (cleanNote != null && cleanNote.length > maxNoteLength) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 400,
        error: 'Note must be $maxNoteLength characters or fewer.',
      );
    }

    if (estimatedDurationMinutes != null &&
        (estimatedDurationMinutes <= 0 ||
            estimatedDurationMinutes > maxEstimatedDurationMinutes)) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 400,
        error:
            'estimatedDurationMinutes must be between 1 and $maxEstimatedDurationMinutes.',
      );
    }

    final familyRef = db.collection('families').doc(familyId);
    final familySnap = await familyRef.get();
    if (!familySnap.exists) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 404,
        error: 'Family not found.',
      );
    }

    final familyData = familySnap.data() ?? const <String, dynamic>{};
    final rawMembers = familyData['members'];
    final members = rawMembers is Map
        ? Map<String, dynamic>.from(rawMembers)
        : const <String, dynamic>{};

    if (!members.containsKey(callerUid)) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 403,
        error: 'Forbidden: Caller is not a member of this family.',
      );
    }
    if (!members.containsKey(targetUserId)) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 400,
        error: 'Target partner is not a member of this family.',
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final requesterName = _memberDisplayName(
      members[callerUid],
      fallback: 'Your partner',
    );
    final targetName = _memberDisplayName(
      members[targetUserId],
      fallback: 'Partner',
    );

    final familyInstRef = familyRef.collection('instances').doc(instanceId);
    final personalInstRef = db
        .collection('users')
        .doc(callerUid)
        .collection('instances')
        .doc(instanceId);
    final pendingQuery = familyRef
        .collection('helpRequests')
        .where('instanceId', '==', instanceId);

    final txResult = await db.runTransaction<PartnerHelpActionResult>(
      (tx) async {
        // Locate the authoritative TaskInstance inside the transaction.
        DocumentSnapshot? sourceSnap;
        var resolvedIsFamily = false;
        if (isFamilyTask != false) {
          final famSnap = await tx.get(familyInstRef);
          if (famSnap.exists && famSnap.data() != null) {
            sourceSnap = famSnap;
            resolvedIsFamily = true;
          }
        }
        if (sourceSnap == null) {
          final persSnap = await tx.get(personalInstRef);
          if (persSnap.exists && persSnap.data() != null) {
            sourceSnap = persSnap;
            resolvedIsFamily = false;
          }
        }

        if (sourceSnap == null || sourceSnap.data() == null) {
          return const PartnerHelpActionResult(
            success: false,
            statusCode: 404,
            error: 'Task instance not found.',
          );
        }

        final sourceData = Map<String, dynamic>.from(sourceSnap.data()!);
        sourceData['id'] ??= sourceSnap.id;
        final sourceInstance = TaskInstance.fromMap(sourceData);
        if (sourceInstance.status != TaskStatus.pending) {
          return const PartnerHelpActionResult(
            success: false,
            statusCode: 409,
            error: 'Cannot request help for a task that is no longer pending.',
          );
        }

        if (resolvedIsFamily) {
          if (sourceInstance.familyCompletionMode ==
              FamilyCompletionMode.individual) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 400,
              error:
                  'Individual family tasks must be completed by each member and cannot be handed off.',
            );
          }
          if (sourceInstance.assignedUserId == targetUserId) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 400,
              error: 'This task is already assigned to the selected partner.',
            );
          }
          if (sourceInstance.assignedUserId != null &&
              sourceInstance.assignedUserId != callerUid) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 403,
              error:
                  'Forbidden: Cannot hand off a family task assigned to another member.',
            );
          }
        }

        // Enforce at most one active pending help request per (familyId, instanceId).
        final existingSnap = await tx.getQuery(pendingQuery);
        for (final existingDoc in existingSnap.docs) {
          final existingData = existingDoc.data();
          if (existingData == null) continue;
          final parsed = PartnerHelpRequest.fromMap(
            existingData,
            idOverride: existingDoc.id,
          );
          if (!parsed.isPending) continue;
          if (parsed.targetUserId == targetUserId) {
            return PartnerHelpActionResult(
              success: true,
              statusCode: 200,
              request: parsed,
              alreadyPending: true,
            );
          }
          return PartnerHelpActionResult(
            success: false,
            statusCode: 409,
            error:
                'A help request for this task is already pending with another family member.',
            request: parsed,
          );
        }

        // Derive task metadata authoritatively from the stored TaskInstance
        // so clients cannot spoof titles or scheduled dates.
        final resolvedTitle = sourceInstance.title.trim().isNotEmpty
            ? sourceInstance.title.trim()
            : ((taskTitle != null && taskTitle.trim().isNotEmpty)
                ? taskTitle.trim()
                : 'Task');
        final resolvedDesc = sourceInstance.description.trim();
        final resolvedDate = sourceInstance.scheduledDate;

        final requestDocRef = idGenerator != null
            ? familyRef.collection('helpRequests').doc(idGenerator!())
            : familyRef.collection('helpRequests').doc();

        final helpRequest = PartnerHelpRequest(
          id: requestDocRef.id,
          familyId: familyId,
          instanceId: instanceId,
          scheduleId: sourceInstance.scheduleId.isNotEmpty
              ? sourceInstance.scheduleId
              : scheduleId,
          isFamilyTask: resolvedIsFamily,
          taskTitle: resolvedTitle,
          taskDescription: resolvedDesc,
          scheduledDate: resolvedDate,
          estimatedDurationMinutes: estimatedDurationMinutes,
          requestedByUserId: callerUid,
          requestedByName: requesterName,
          targetUserId: targetUserId,
          targetUserName: targetName,
          reason: reason,
          note: cleanNote,
          status: PartnerHelpStatus.pending,
          createdAt: effectiveNow,
        );

        tx.set(requestDocRef, helpRequest.toMap());
        return PartnerHelpActionResult(
          success: true,
          statusCode: 200,
          request: helpRequest,
        );
      },
    );

    if (!txResult.success ||
        txResult.alreadyPending ||
        txResult.request == null) {
      return txResult;
    }

    final helpRequest = txResult.request!;
    final pushBody = cleanNote != null
        ? '$requesterName needs help with "${helpRequest.taskTitle}": $cleanNote'
        : '$requesterName asked if you can take "${helpRequest.taskTitle}"';

    final sentCount = await _sendPushToUser(
      userId: targetUserId,
      title: 'Help requested: ${helpRequest.taskTitle}',
      body: pushBody,
      data: {
        'type': 'partner_help_request',
        'requestId': helpRequest.id,
        'familyId': familyId,
        'instanceId': helpRequest.instanceId,
        'scheduleId': helpRequest.scheduleId,
        'taskTitle': helpRequest.taskTitle,
        'requestedByUserId': callerUid,
        'requestedByName': requesterName,
        'reason': reason.value,
        if (cleanNote != null) 'note': cleanNote,
      },
      // Data-only high-priority on Android so the Flutter background handler
      // displays actionable Accept / Can't today buttons mirrored to Wear OS,
      // paired with APNs category on iOS for native Accept / Can't today actions.
      androidChannelId: null,
      apnsCategory: partnerHelpCategoryId,
    );

    return PartnerHelpActionResult(
      success: true,
      statusCode: 200,
      request: helpRequest,
      pushSentCount: sentCount,
    );
  }

  /// Processes an `'accept'`, `'decline'`, or `'cancel'` response on a pending
  /// partner help request inside a Firestore transaction, atomically
  /// reassigning (or promoting) the task on accept and notifying the requester
  /// via FCM after commit.
  Future<PartnerHelpActionResult> respondHelp({
    required String callerUid,
    required String familyId,
    required String requestId,
    required String action,
    DateTime? now,
  }) async {
    final normalizedAction = action.trim().toLowerCase();
    if (familyId.trim().isEmpty ||
        requestId.trim().isEmpty ||
        (normalizedAction != 'accept' &&
            normalizedAction != 'decline' &&
            normalizedAction != 'cancel')) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 400,
        error:
            'Invalid request: familyId, requestId, and action (accept | decline | cancel) are required.',
      );
    }

    final familyRef = db.collection('families').doc(familyId);
    final familySnap = await familyRef.get();
    if (!familySnap.exists) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 404,
        error: 'Family not found.',
      );
    }

    final familyData = familySnap.data() ?? const <String, dynamic>{};
    final rawMembers = familyData['members'];
    final members = rawMembers is Map
        ? Map<String, dynamic>.from(rawMembers)
        : const <String, dynamic>{};

    if (!members.containsKey(callerUid)) {
      return const PartnerHelpActionResult(
        success: false,
        statusCode: 403,
        error: 'Forbidden: Caller is not a member of this family.',
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final requestRef = familyRef.collection('helpRequests').doc(requestId);

    final txResult = await db.runTransaction<PartnerHelpActionResult>(
      (tx) async {
        final requestSnap = await tx.get(requestRef);
        if (!requestSnap.exists || requestSnap.data() == null) {
          return const PartnerHelpActionResult(
            success: false,
            statusCode: 404,
            error: 'Help request not found.',
          );
        }

        final existing = PartnerHelpRequest.fromMap(
          requestSnap.data()!,
          idOverride: requestSnap.id,
        );
        if (!existing.isPending) {
          return PartnerHelpActionResult(
            success: false,
            statusCode: 409,
            error: 'Help request has already been ${existing.status.value}.',
            request: existing,
          );
        }

        // Verify caller authorization per action.
        if (normalizedAction == 'cancel') {
          if (callerUid != existing.requestedByUserId) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 403,
              error:
                  'Forbidden: Only the requester can cancel this help request.',
            );
          }
          final cancelled = existing.copyWith(
            status: PartnerHelpStatus.cancelled,
            respondedAt: effectiveNow,
          );
          tx.set(requestRef, cancelled.toMap());
          return PartnerHelpActionResult(
            success: true,
            statusCode: 200,
            request: cancelled,
          );
        }

        if (callerUid != existing.targetUserId) {
          return const PartnerHelpActionResult(
            success: false,
            statusCode: 403,
            error:
                'Forbidden: Only the target partner can accept or decline this help request.',
          );
        }

        if (normalizedAction == 'decline') {
          final declined = existing.copyWith(
            status: PartnerHelpStatus.declined,
            respondedAt: effectiveNow,
          );
          tx.set(requestRef, declined.toMap());
          return PartnerHelpActionResult(
            success: true,
            statusCode: 200,
            request: declined,
          );
        }

        // Action == 'accept': atomically hand off task instance and mark request accepted.
        String? handoffInstanceId;

        if (existing.isFamilyTask) {
          final familyInstRef =
              familyRef.collection('instances').doc(existing.instanceId);
          final familyInstSnap = await tx.get(familyInstRef);
          if (!familyInstSnap.exists || familyInstSnap.data() == null) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 404,
              error: 'Source family task instance could not be found.',
            );
          }

          final instData = Map<String, dynamic>.from(familyInstSnap.data()!);
          instData['id'] ??= familyInstSnap.id;
          final inst = TaskInstance.fromMap(instData);
          if (inst.status != TaskStatus.pending) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 409,
              error: 'Task is no longer pending and cannot be reassigned.',
            );
          }
          if (inst.familyCompletionMode == FamilyCompletionMode.individual) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 409,
              error: 'Individual family tasks cannot be reassigned.',
            );
          }
          if (inst.assignedUserId != null &&
              inst.assignedUserId != existing.requestedByUserId) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 409,
              error: 'Task has already been reassigned to another member.',
            );
          }

          // Clear requester's plannedStartMinute/plannedEndMinute so the
          // partner's DayPlanSolver slots the task into their own open time.
          final reassigned = inst.copyWith(
            assignedUserId: existing.targetUserId,
            statusReason: InstanceStatusReason.partnerHandoff.value,
            lastModifiedByUserId: callerUid,
            updatedAt: effectiveNow,
            clearPlannedStartMinute: true,
            clearPlannedEndMinute: true,
          );
          tx.set(familyInstRef, reassigned.toFirestore());
        } else {
          // Personal task handoff: promote a one-off task + instance into the
          // family collection assigned to the partner, and mark the requester's
          // personal instance as skipped (partner_handoff) so both schedules
          // stay cleanly in sync without FamilySchedulerService sweeping it.
          final personalInstRef = db
              .collection('users')
              .doc(existing.requestedByUserId)
              .collection('instances')
              .doc(existing.instanceId);
          final personalInstSnap = await tx.get(personalInstRef);
          if (!personalInstSnap.exists || personalInstSnap.data() == null) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 404,
              error: 'Source task instance could not be found for handoff.',
            );
          }

          final personalData =
              Map<String, dynamic>.from(personalInstSnap.data()!);
          personalData['id'] ??= personalInstSnap.id;
          final personalInst = TaskInstance.fromMap(personalData);
          if (personalInst.status != TaskStatus.pending) {
            return const PartnerHelpActionResult(
              success: false,
              statusCode: 409,
              error: 'Task is no longer pending and cannot be handed off.',
            );
          }

          final handoffScheduleId = 'S-handoff-${existing.id}';
          final handoffRuleId = 'R-handoff-${existing.id}';
          handoffInstanceId = 'I-handoff-${existing.id}';

          final validDuration = existing.estimatedDurationMinutes != null &&
                  existing.estimatedDurationMinutes! > 0 &&
                  existing.estimatedDurationMinutes! <=
                      maxEstimatedDurationMinutes
              ? Duration(minutes: existing.estimatedDurationMinutes!)
              : null;

          final oneOffRule = OneOffSchedule(
            id: handoffRuleId,
            date: personalInst.scheduledDate,
            startRelativeTime: personalInst.startRelativeTime,
            dueRelativeTime: personalInst.dueRelativeTime,
            notificationRelativeTimes: personalInst.notificationRelativeTimes,
          );
          final handoffSchedule = TaskSchedule(
            id: handoffScheduleId,
            title: personalInst.title,
            description: personalInst.description,
            priority: personalInst.priority,
            estimatedDuration: validDuration,
            isFamily: true,
            assignedUserId: existing.targetUserId,
            schedules: [oneOffRule],
            lastSpawnedDate: personalInst.scheduledDate,
            updatedAt: effectiveNow,
          );
          // Omit plannedStartMinute / plannedEndMinute so the partner's
          // DayPlanSolver chooses a slot in the partner's open schedule.
          final handoffInstance = TaskInstance(
            id: handoffInstanceId,
            scheduleId: handoffScheduleId,
            ruleId: handoffRuleId,
            title: personalInst.title,
            description: personalInst.description,
            priority: personalInst.priority,
            isFamily: true,
            assignedUserId: existing.targetUserId,
            scheduledDate: personalInst.scheduledDate,
            startRelativeTime: personalInst.startRelativeTime,
            dueRelativeTime: personalInst.dueRelativeTime,
            notificationRelativeTimes: personalInst.notificationRelativeTimes,
            status: TaskStatus.pending,
            statusReason: InstanceStatusReason.partnerHandoff.value,
            lastModifiedByUserId: callerUid,
            updatedAt: effectiveNow,
          );

          final skippedPersonal = personalInst.copyWith(
            status: TaskStatus.skipped,
            statusReason: InstanceStatusReason.partnerHandoff.value,
            lastModifiedByUserId: callerUid,
            updatedAt: effectiveNow,
          );

          tx.set(
            familyRef.collection('tasks').doc(handoffScheduleId),
            handoffSchedule.toFirestore(),
          );
          tx.set(
            familyRef.collection('instances').doc(handoffInstanceId),
            handoffInstance.toFirestore(),
          );
          tx.set(personalInstRef, skippedPersonal.toFirestore());
        }

        final accepted = existing.copyWith(
          status: PartnerHelpStatus.accepted,
          respondedAt: effectiveNow,
          handoffInstanceId: handoffInstanceId,
        );
        tx.set(requestRef, accepted.toMap());
        return PartnerHelpActionResult(
          success: true,
          statusCode: 200,
          request: accepted,
        );
      },
    );

    if (!txResult.success || txResult.request == null) {
      return txResult;
    }

    final resolvedRequest = txResult.request!;
    if (normalizedAction == 'cancel') {
      return txResult;
    }

    final partnerName = _memberDisplayName(
      members[resolvedRequest.targetUserId],
      fallback: resolvedRequest.targetUserName.isNotEmpty
          ? resolvedRequest.targetUserName
          : 'Your partner',
    );

    final int sentCount;
    if (normalizedAction == 'decline') {
      sentCount = await _sendPushToUser(
        userId: resolvedRequest.requestedByUserId,
        title: "$partnerName can't take \"${resolvedRequest.taskTitle}\"",
        body: 'Tap to adjust your schedule or pick another slot.',
        data: {
          'type': 'partner_help_response',
          'requestId': resolvedRequest.id,
          'familyId': familyId,
          'instanceId': resolvedRequest.instanceId,
          'status': PartnerHelpStatus.declined.value,
          'taskTitle': resolvedRequest.taskTitle,
          'responderName': partnerName,
        },
        androidChannelId: partnerHelpChannelId,
      );
    } else {
      sentCount = await _sendPushToUser(
        userId: resolvedRequest.requestedByUserId,
        title: '$partnerName accepted "${resolvedRequest.taskTitle}"',
        body: 'Your task has been handed off to $partnerName.',
        data: {
          'type': 'partner_help_response',
          'requestId': resolvedRequest.id,
          'familyId': familyId,
          'instanceId':
              resolvedRequest.handoffInstanceId ?? resolvedRequest.instanceId,
          'status': PartnerHelpStatus.accepted.value,
          'taskTitle': resolvedRequest.taskTitle,
          'responderName': partnerName,
        },
        androidChannelId: partnerHelpChannelId,
      );
    }

    return PartnerHelpActionResult(
      success: true,
      statusCode: 200,
      request: resolvedRequest,
      pushSentCount: sentCount,
    );
  }

  Future<int> _sendPushToUser({
    required String userId,
    required String title,
    required String body,
    required Map<String, String> data,
    String? androidChannelId,
    String? apnsCategory,
  }) async {
    final msgService = messaging;
    if (msgService == null) return 0;

    try {
      final devicesSnap =
          await db.collection('users').doc(userId).collection('devices').get();
      if (devicesSnap.empty) return 0;

      final tokenToDeviceRefs = <String, List<DocumentReference>>{};
      for (final doc in devicesSnap.docs) {
        final token = (doc.data()?['fcmToken'] as String?)?.trim();
        if (token != null && token.isNotEmpty) {
          tokenToDeviceRefs.putIfAbsent(token, () => []).add(doc.ref);
        }
      }
      if (tokenToDeviceRefs.isEmpty) return 0;

      final result = await msgService.sendEachForMulticast(
        tokens: tokenToDeviceRefs.keys.toList(),
        title: title,
        body: body,
        data: data,
        androidChannelId: androidChannelId,
        apnsCategory: apnsCategory,
      );

      // Automatically prune dead / unregistered tokens so future sends stay clean.
      if (result.invalidTokens.isNotEmpty) {
        final pruneOps = <void Function(WriteBatch)>[];
        for (final deadToken in result.invalidTokens) {
          final refs = tokenToDeviceRefs[deadToken] ?? const [];
          for (final ref in refs) {
            pruneOps.add((batch) => batch.delete(ref));
          }
        }
        await commitOperationsInChunks(db, pruneOps);
      }

      return result.successCount;
    } catch (e) {
      logWarn('Failed sending partner help push to $userId: $e');
      return 0;
    }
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
