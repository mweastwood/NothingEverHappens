import '../logic/day_plan_solver.dart';
import 'civil_day.dart';
import 'daily_time_block.dart';
import 'date_time_parser.dart';
import 'partner_help_request.dart';
import 'planning_policy.dart';
import 'task_priority.dart';

/// Compact task representation for Wear OS Tiles and external clients.
class DayPlanTileTask {
  final String instanceId;
  final String scheduleId;
  final String title;
  final int startMinute;
  final int endMinute;
  final bool isPinned;
  final bool isFamily;
  final TaskPriority priority;
  final OverbookPolicy overbookPolicy;

  const DayPlanTileTask({
    required this.instanceId,
    required this.scheduleId,
    required this.title,
    required this.startMinute,
    required this.endMinute,
    this.isPinned = false,
    this.isFamily = false,
    this.priority = TaskPriority.medium,
    this.overbookPolicy = OverbookPolicy.punt,
  });

  int get durationMinutes => (endMinute - startMinute).clamp(0, 1440);

  Map<String, dynamic> toJson() => {
        'instanceId': instanceId,
        'scheduleId': scheduleId,
        'title': title,
        'startMinute': startMinute,
        'endMinute': endMinute,
        'isPinned': isPinned,
        'isFamily': isFamily,
        'priority': priority.name,
        'overbookPolicy': overbookPolicy.toJson(),
      };

  factory DayPlanTileTask.fromJson(Map<String, dynamic> json) {
    final rawPriority = json['priority']?.toString() ?? 'medium';
    final priority = TaskPriority.values.firstWhere(
      (p) => p.name == rawPriority,
      orElse: () => TaskPriority.medium,
    );
    return DayPlanTileTask(
      instanceId: json['instanceId']?.toString() ?? '',
      scheduleId: json['scheduleId']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      startMinute: (json['startMinute'] as num?)?.toInt() ?? 0,
      endMinute: (json['endMinute'] as num?)?.toInt() ?? 0,
      isPinned: json['isPinned'] as bool? ?? false,
      isFamily: json['isFamily'] as bool? ?? false,
      priority: priority,
      overbookPolicy:
          OverbookPolicy.tryParse(json['overbookPolicy']?.toString()) ??
              OverbookPolicy.punt,
    );
  }
}

/// Compact incoming partner-help request card for Wear OS Tiles.
class DayPlanTileHelpRequest {
  final String requestId;
  final String familyId;
  final String taskTitle;
  final String requestedByName;
  final String? note;

  const DayPlanTileHelpRequest({
    required this.requestId,
    required this.familyId,
    required this.taskTitle,
    required this.requestedByName,
    this.note,
  });

  Map<String, dynamic> toJson() => {
        'requestId': requestId,
        'familyId': familyId,
        'taskTitle': taskTitle,
        'requestedByName': requestedByName,
        if (note != null && note!.isNotEmpty) 'note': note,
      };

  factory DayPlanTileHelpRequest.fromJson(Map<String, dynamic> json) {
    final rawNote = json['note']?.toString().trim();
    return DayPlanTileHelpRequest(
      requestId: json['requestId']?.toString() ?? '',
      familyId: json['familyId']?.toString() ?? '',
      taskTitle: json['taskTitle']?.toString() ?? '',
      requestedByName: json['requestedByName']?.toString() ?? '',
      note: (rawNote != null && rawNote.isNotEmpty) ? rawNote : null,
    );
  }
}

/// Compact summary of pending confirm-first proposal adjustments.
class DayPlanTileProposalSummary {
  final int shiftCount;
  final int puntCount;
  final int skipCount;
  final int funBorrowCount;
  final int conflictCount;

  const DayPlanTileProposalSummary({
    this.shiftCount = 0,
    this.puntCount = 0,
    this.skipCount = 0,
    this.funBorrowCount = 0,
    this.conflictCount = 0,
  });

  bool get hasMajorChanges =>
      puntCount > 0 || skipCount > 0 || funBorrowCount > 0 || conflictCount > 0;

  Map<String, dynamic> toJson() => {
        'shiftCount': shiftCount,
        'puntCount': puntCount,
        'skipCount': skipCount,
        'funBorrowCount': funBorrowCount,
        'conflictCount': conflictCount,
      };

  factory DayPlanTileProposalSummary.fromJson(Map<String, dynamic> json) {
    return DayPlanTileProposalSummary(
      shiftCount: (json['shiftCount'] as num?)?.toInt() ?? 0,
      puntCount: (json['puntCount'] as num?)?.toInt() ?? 0,
      skipCount: (json['skipCount'] as num?)?.toInt() ?? 0,
      funBorrowCount: (json['funBorrowCount'] as num?)?.toInt() ?? 0,
      conflictCount: (json['conflictCount'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Compact, JSON-serializable snapshot of a user's planned day for the
/// standalone Wear OS Tile (`DataStore` cache) and lightweight API clients.
class DayPlanTileSnapshot {
  final CivilDay day;
  final DateTime generatedAt;
  final int timezoneOffsetMinutes;
  final int totalOpenMinutes;
  final int usableOpenMinutes;
  final int plannedMinutes;
  final int remainingPendingCount;
  final int completedTodayCount;
  final String? activeBlockLabel;
  final TimeBlockCategory? activeBlockCategory;
  final int? nextOpenMinute;
  final List<DayPlanTileTask> upNext;
  final List<DayPlanTileHelpRequest> incomingHelpRequests;
  final DayPlanTileProposalSummary pendingProposal;
  final String? familyId;
  final String? defaultPartnerUserId;
  final String? defaultPartnerName;

  const DayPlanTileSnapshot({
    required this.day,
    required this.generatedAt,
    this.timezoneOffsetMinutes = 0,
    this.totalOpenMinutes = 0,
    this.usableOpenMinutes = 0,
    this.plannedMinutes = 0,
    this.remainingPendingCount = 0,
    this.completedTodayCount = 0,
    this.activeBlockLabel,
    this.activeBlockCategory,
    this.nextOpenMinute,
    this.upNext = const [],
    this.incomingHelpRequests = const [],
    this.pendingProposal = const DayPlanTileProposalSummary(),
    this.familyId,
    this.defaultPartnerUserId,
    this.defaultPartnerName,
  });

  bool get hasMajorProposal => pendingProposal.hasMajorChanges;

  /// Builds a [DayPlanTileSnapshot] directly from a solved [DayPlanResult].
  factory DayPlanTileSnapshot.fromPlan({
    required DayPlanResult plan,
    required DateTime generatedAt,
    required int nowMinuteOfDay,
    int timezoneOffsetMinutes = 0,
    int completedTodayCount = 0,
    int totalPendingTodayCount = 0,
    List<PartnerHelpRequest> incomingHelpRequests = const [],
    Map<String, OverbookPolicy> overbookPoliciesByScheduleId = const {},
    String? familyId,
    String? defaultPartnerUserId,
    String? defaultPartnerName,
    int maxUpNext = 3,
  }) {
    final safeNow = nowMinuteOfDay.clamp(0, 1440);
    final safeMaxUpNext = maxUpNext < 0 ? 0 : maxUpNext;
    String? activeLabel;
    TimeBlockCategory? activeCategory;
    TimeBlockProtection? activeProtection;
    int activeEndMinute = -1;

    for (final span in plan.blocks) {
      if (safeNow >= span.startMinute && safeNow < span.endMinute) {
        final isHigherPriority = activeLabel == null ||
            (span.block.protection == TimeBlockProtection.hard &&
                activeProtection != TimeBlockProtection.hard) ||
            (span.block.protection == activeProtection &&
                span.endMinute > activeEndMinute);
        if (isHigherPriority) {
          activeLabel = span.block.label;
          activeCategory = span.block.category;
          activeProtection = span.block.protection;
          activeEndMinute = span.endMinute;
        }
      }
    }

    // Merge all overlapping and adjacent blocks to find the true next open minute.
    int? nextOpen;
    if (activeLabel != null) {
      final mergedBlocks = TimeInterval.merge(
        plan.blocks.map((span) => span.interval).toList(growable: false),
      );
      for (final interval in mergedBlocks) {
        if (safeNow >= interval.startMinute && safeNow < interval.endMinute) {
          nextOpen = interval.endMinute < 1440 ? interval.endMinute : null;
          break;
        }
      }
    }

    final sortedSlots = List<DayPlanSlot>.from(plan.slots)
      ..sort((a, b) => a.startMinute.compareTo(b.startMinute));

    final upNextTasks = sortedSlots.take(safeMaxUpNext).map((slot) {
      final policy = overbookPoliciesByScheduleId[slot.instance.scheduleId] ??
          OverbookPolicy.punt;
      return DayPlanTileTask(
        instanceId: slot.instance.id,
        scheduleId: slot.instance.scheduleId,
        title: slot.instance.title,
        startMinute: slot.startMinute,
        endMinute: slot.endMinute,
        isPinned: slot.isPinned,
        isFamily: slot.instance.isFamily,
        priority: slot.instance.priority,
        overbookPolicy: policy,
      );
    }).toList(growable: false);

    final pendingHelp = incomingHelpRequests
        .where((r) => r.isPending)
        .take(2)
        .map(
          (r) => DayPlanTileHelpRequest(
            requestId: r.id,
            familyId: r.familyId,
            taskTitle: r.taskTitle,
            requestedByName: r.requestedByName,
            note: r.note,
          ),
        )
        .toList(growable: false);

    final remainingCount = totalPendingTodayCount > sortedSlots.length
        ? totalPendingTodayCount
        : sortedSlots.length;

    return DayPlanTileSnapshot(
      day: plan.day,
      generatedAt: generatedAt.toUtc(),
      timezoneOffsetMinutes: timezoneOffsetMinutes,
      totalOpenMinutes: plan.totalOpenMinutes,
      usableOpenMinutes: plan.usableBudgetMinutes,
      plannedMinutes: plan.plannedMinutes,
      remainingPendingCount: remainingCount,
      completedTodayCount: completedTodayCount,
      activeBlockLabel: activeLabel,
      activeBlockCategory: activeCategory,
      nextOpenMinute: nextOpen,
      upNext: upNextTasks,
      incomingHelpRequests: pendingHelp,
      pendingProposal: DayPlanTileProposalSummary(
        shiftCount: plan.proposal.shifts.length,
        puntCount: plan.proposal.punts.length,
        skipCount: plan.proposal.skips.length,
        funBorrowCount: plan.proposal.funBorrows.length,
        conflictCount: plan.proposal.conflicts.length,
      ),
      familyId: familyId,
      defaultPartnerUserId: defaultPartnerUserId,
      defaultPartnerName: defaultPartnerName,
    );
  }

  Map<String, dynamic> toJson() => {
        'day': day.toIso8601String(),
        'generatedAt': generatedAt.toUtc().toIso8601String(),
        'timezoneOffsetMinutes': timezoneOffsetMinutes,
        'totalOpenMinutes': totalOpenMinutes,
        'usableOpenMinutes': usableOpenMinutes,
        'plannedMinutes': plannedMinutes,
        'remainingPendingCount': remainingPendingCount,
        'completedTodayCount': completedTodayCount,
        if (activeBlockLabel != null) 'activeBlockLabel': activeBlockLabel,
        if (activeBlockCategory != null)
          'activeBlockCategory': activeBlockCategory!.toJson(),
        if (nextOpenMinute != null) 'nextOpenMinute': nextOpenMinute,
        'upNext': upNext.map((t) => t.toJson()).toList(),
        'incomingHelpRequests':
            incomingHelpRequests.map((r) => r.toJson()).toList(),
        'pendingProposal': pendingProposal.toJson(),
        if (familyId != null) 'familyId': familyId,
        if (defaultPartnerUserId != null)
          'defaultPartnerUserId': defaultPartnerUserId,
        if (defaultPartnerName != null)
          'defaultPartnerName': defaultPartnerName,
      };

  factory DayPlanTileSnapshot.fromJson(Map<String, dynamic> json) {
    final rawDay = json['day'];
    CivilDay? parsedDay;
    if (rawDay is String && rawDay.isNotEmpty) {
      parsedDay = CivilDay.tryParse(rawDay);
    } else if (rawDay is Map) {
      try {
        parsedDay = CivilDay.fromJson(Map<String, dynamic>.from(rawDay));
      } catch (_) {
        parsedDay = null;
      }
    }
    final day = parsedDay ?? CivilDay.fromDateTime(DateTime.now().toUtc());

    final rawUpNext = json['upNext'] as List<dynamic>? ?? const [];
    final rawHelp = json['incomingHelpRequests'] as List<dynamic>? ?? const [];
    final rawProposal = json['pendingProposal'];

    return DayPlanTileSnapshot(
      day: day,
      generatedAt: parseFlexibleDateTime(json['generatedAt']) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      timezoneOffsetMinutes:
          (json['timezoneOffsetMinutes'] as num?)?.toInt() ?? 0,
      totalOpenMinutes: (json['totalOpenMinutes'] as num?)?.toInt() ?? 0,
      usableOpenMinutes: (json['usableOpenMinutes'] as num?)?.toInt() ?? 0,
      plannedMinutes: (json['plannedMinutes'] as num?)?.toInt() ?? 0,
      remainingPendingCount:
          (json['remainingPendingCount'] as num?)?.toInt() ?? 0,
      completedTodayCount: (json['completedTodayCount'] as num?)?.toInt() ?? 0,
      activeBlockLabel: json['activeBlockLabel'] as String?,
      activeBlockCategory: json['activeBlockCategory'] != null
          ? TimeBlockCategory.fromString(
              json['activeBlockCategory']?.toString(),
            )
          : null,
      nextOpenMinute: (json['nextOpenMinute'] as num?)?.toInt(),
      upNext: rawUpNext
          .whereType<Map>()
          .map((m) => DayPlanTileTask.fromJson(Map<String, dynamic>.from(m)))
          .toList(growable: false),
      incomingHelpRequests: rawHelp
          .whereType<Map>()
          .map(
            (m) =>
                DayPlanTileHelpRequest.fromJson(Map<String, dynamic>.from(m)),
          )
          .toList(growable: false),
      pendingProposal: rawProposal is Map
          ? DayPlanTileProposalSummary.fromJson(
              Map<String, dynamic>.from(rawProposal),
            )
          : const DayPlanTileProposalSummary(),
      familyId: json['familyId'] as String?,
      defaultPartnerUserId: json['defaultPartnerUserId'] as String?,
      defaultPartnerName: json['defaultPartnerName'] as String?,
    );
  }
}
