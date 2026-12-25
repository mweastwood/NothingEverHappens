import 'civil_day.dart';
import 'date_time_parser.dart';

/// Lifecycle status of a partner help / task handoff request.
enum PartnerHelpStatus {
  pending('pending'),
  accepted('accepted'),
  declined('declined'),
  cancelled('cancelled');

  const PartnerHelpStatus(this.value);
  final String value;

  String toJson() => value;

  static PartnerHelpStatus fromString(String? raw) {
    switch (raw?.toLowerCase()) {
      case 'accepted':
        return PartnerHelpStatus.accepted;
      case 'declined':
        return PartnerHelpStatus.declined;
      case 'cancelled':
        return PartnerHelpStatus.cancelled;
      case 'pending':
      default:
        return PartnerHelpStatus.pending;
    }
  }
}

/// Structured reason why the requester is asking a family partner for help.
enum PartnerHelpReason {
  runningBehind('running_behind'),
  overbooked('overbooked'),
  lowEnergy('low_energy'),
  custom('custom');

  const PartnerHelpReason(this.value);
  final String value;

  String toJson() => value;

  static PartnerHelpReason fromString(String? raw) {
    switch (raw?.toLowerCase()) {
      case 'overbooked':
        return PartnerHelpReason.overbooked;
      case 'low_energy':
        return PartnerHelpReason.lowEnergy;
      case 'custom':
        return PartnerHelpReason.custom;
      case 'running_behind':
      default:
        return PartnerHelpReason.runningBehind;
    }
  }
}

/// A family partner help / task handoff request stored under
/// `families/{familyId}/helpRequests/{id}`.
class PartnerHelpRequest {
  final String id;
  final String familyId;
  final String instanceId;
  final String scheduleId;
  final bool isFamilyTask;
  final String taskTitle;
  final String taskDescription;
  final CivilDay scheduledDate;
  final int? estimatedDurationMinutes;
  final String requestedByUserId;
  final String requestedByName;
  final String targetUserId;
  final String targetUserName;
  final PartnerHelpReason reason;
  final String? note;
  final PartnerHelpStatus status;
  final DateTime createdAt;
  final DateTime? respondedAt;

  /// When a personal task is accepted by a partner, the backend creates a
  /// one-off family handoff instance so it syncs cleanly to the partner's
  /// device. This records that newly created instance ID (if applicable).
  final String? handoffInstanceId;

  const PartnerHelpRequest({
    required this.id,
    required this.familyId,
    required this.instanceId,
    required this.scheduleId,
    required this.isFamilyTask,
    required this.taskTitle,
    this.taskDescription = '',
    required this.scheduledDate,
    this.estimatedDurationMinutes,
    required this.requestedByUserId,
    this.requestedByName = '',
    required this.targetUserId,
    this.targetUserName = '',
    this.reason = PartnerHelpReason.runningBehind,
    this.note,
    this.status = PartnerHelpStatus.pending,
    required this.createdAt,
    this.respondedAt,
    this.handoffInstanceId,
  });

  bool get isPending => status == PartnerHelpStatus.pending;

  PartnerHelpRequest copyWith({
    String? id,
    String? familyId,
    String? instanceId,
    String? scheduleId,
    bool? isFamilyTask,
    String? taskTitle,
    String? taskDescription,
    CivilDay? scheduledDate,
    int? estimatedDurationMinutes,
    String? requestedByUserId,
    String? requestedByName,
    String? targetUserId,
    String? targetUserName,
    PartnerHelpReason? reason,
    String? note,
    PartnerHelpStatus? status,
    DateTime? createdAt,
    DateTime? respondedAt,
    String? handoffInstanceId,
  }) {
    return PartnerHelpRequest(
      id: id ?? this.id,
      familyId: familyId ?? this.familyId,
      instanceId: instanceId ?? this.instanceId,
      scheduleId: scheduleId ?? this.scheduleId,
      isFamilyTask: isFamilyTask ?? this.isFamilyTask,
      taskTitle: taskTitle ?? this.taskTitle,
      taskDescription: taskDescription ?? this.taskDescription,
      scheduledDate: scheduledDate ?? this.scheduledDate,
      estimatedDurationMinutes:
          estimatedDurationMinutes ?? this.estimatedDurationMinutes,
      requestedByUserId: requestedByUserId ?? this.requestedByUserId,
      requestedByName: requestedByName ?? this.requestedByName,
      targetUserId: targetUserId ?? this.targetUserId,
      targetUserName: targetUserName ?? this.targetUserName,
      reason: reason ?? this.reason,
      note: note ?? this.note,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
      respondedAt: respondedAt ?? this.respondedAt,
      handoffInstanceId: handoffInstanceId ?? this.handoffInstanceId,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'familyId': familyId,
      'instanceId': instanceId,
      'scheduleId': scheduleId,
      'isFamilyTask': isFamilyTask,
      'taskTitle': taskTitle,
      'taskDescription': taskDescription,
      'scheduledDate': scheduledDate.toJson(),
      'estimatedDurationMinutes': estimatedDurationMinutes,
      'requestedByUserId': requestedByUserId,
      'requestedByName': requestedByName,
      'targetUserId': targetUserId,
      'targetUserName': targetUserName,
      'reason': reason.toJson(),
      'note': note,
      'status': status.toJson(),
      'createdAt': createdAt.toUtc().toIso8601String(),
      'respondedAt': respondedAt?.toUtc().toIso8601String(),
      'handoffInstanceId': handoffInstanceId,
    };
  }

  factory PartnerHelpRequest.fromMap(
    Map<String, dynamic> map, {
    String? idOverride,
  }) {
    final rawDate = map['scheduledDate'];
    final CivilDay scheduledDay;
    if (rawDate is CivilDay) {
      scheduledDay = rawDate;
    } else if (rawDate is Map) {
      scheduledDay = CivilDay.fromJson(Map<String, dynamic>.from(rawDate));
    } else if (rawDate is String && rawDate.isNotEmpty) {
      scheduledDay = CivilDay.parse(rawDate);
    } else {
      scheduledDay = CivilDay.fromDateTime(DateTime.now());
    }

    final rawNote = map['note'] as String?;
    final trimmedNote =
        (rawNote != null && rawNote.trim().isNotEmpty) ? rawNote.trim() : null;

    return PartnerHelpRequest(
      id: idOverride ?? (map['id'] as String? ?? ''),
      familyId: map['familyId'] as String? ?? '',
      instanceId: map['instanceId'] as String? ?? '',
      scheduleId: map['scheduleId'] as String? ?? '',
      isFamilyTask: map['isFamilyTask'] as bool? ?? true,
      taskTitle: map['taskTitle'] as String? ?? '',
      taskDescription: map['taskDescription'] as String? ?? '',
      scheduledDate: scheduledDay,
      estimatedDurationMinutes:
          (map['estimatedDurationMinutes'] as num?)?.toInt(),
      requestedByUserId: map['requestedByUserId'] as String? ?? '',
      requestedByName: map['requestedByName'] as String? ?? '',
      targetUserId: map['targetUserId'] as String? ?? '',
      targetUserName: map['targetUserName'] as String? ?? '',
      reason: PartnerHelpReason.fromString(map['reason'] as String?),
      note: trimmedNote,
      status: PartnerHelpStatus.fromString(map['status'] as String?),
      createdAt: parseFlexibleDateTime(map['createdAt']) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      respondedAt: parseFlexibleDateTime(map['respondedAt']),
      handoffInstanceId: map['handoffInstanceId'] as String?,
    );
  }
}
