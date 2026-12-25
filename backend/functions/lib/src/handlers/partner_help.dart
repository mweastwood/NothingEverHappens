import 'package:core/core.dart';

import '../interop/firebase_admin.dart';
import '../interop/firebase_functions.dart';
import '../interop/node_interop.dart';
import '../services/partner_help_service.dart';
import 'auth_helpers.dart';

/// HTTP endpoint handler for `POST /requestPartnerHelp`.
Future<void> handleRequestPartnerHelp(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  MessagingService? messaging,
  PartnerHelpService? service,
  DateTime? now,
}) async {
  if (req.method != 'POST') {
    res.status(405).json({
      'success': false,
      'error': 'Method Not Allowed. Use POST.',
    });
    return;
  }

  final verification = await verifyBearerIdToken(req.headers, auth: auth);
  final decoded = verification.decodedToken;
  if (!verification.hasToken || decoded == null || decoded.uid.isEmpty) {
    res.status(401).json({
      'success': false,
      'error': 'Unauthorized: Valid Firebase Auth Bearer token required.',
    });
    return;
  }

  final body = req.body is Map
      ? Map<String, dynamic>.from(req.body as Map)
      : <String, dynamic>{};

  final familyId = (body['familyId'] as String?)?.trim() ?? '';
  final instanceId = (body['instanceId'] as String?)?.trim() ?? '';
  final scheduleId = (body['scheduleId'] as String?)?.trim() ?? '';
  final targetUserId = (body['targetUserId'] as String?)?.trim() ?? '';
  final taskTitle = body['taskTitle'] as String?;
  final taskDescription = body['taskDescription'] as String?;
  final isFamilyTask = body['isFamilyTask'] as bool?;
  final estimatedDurationMinutes =
      (body['estimatedDurationMinutes'] as num?)?.toInt();
  final reason = PartnerHelpReason.fromString(body['reason'] as String?);
  final note = body['note'] as String?;

  CivilDay? scheduledDate;
  final rawDate = body['scheduledDate'];
  if (rawDate is Map) {
    try {
      scheduledDate = CivilDay.fromJson(Map<String, dynamic>.from(rawDate));
    } catch (_) {}
  } else if (rawDate is String && rawDate.isNotEmpty) {
    try {
      scheduledDate = CivilDay.parse(rawDate);
    } catch (_) {}
  }

  try {
    final firestoreDb = db ?? getFirebaseAdminDb();
    MessagingService? msgService = messaging;
    if (msgService == null && service == null) {
      try {
        msgService = getFirebaseAdminMessaging();
      } catch (e) {
        logWarn('FCM messaging unavailable; proceeding without push: $e');
      }
    }

    final helpService =
        service ?? PartnerHelpService(firestoreDb, messaging: msgService);

    final result = await helpService.requestHelp(
      callerUid: decoded.uid,
      familyId: familyId,
      instanceId: instanceId,
      scheduleId: scheduleId,
      targetUserId: targetUserId,
      taskTitle: taskTitle,
      taskDescription: taskDescription,
      scheduledDate: scheduledDate,
      estimatedDurationMinutes: estimatedDurationMinutes,
      isFamilyTask: isFamilyTask,
      reason: reason,
      note: note,
      now: now,
    );

    res.status(result.statusCode).json(result.toJson());
  } catch (error) {
    logError('Error executing requestPartnerHelp:', error);
    res.status(500).json({
      'success': false,
      'error': error.toString().replaceFirst('Exception: ', ''),
    });
  }
}

/// HTTP endpoint handler for `POST /respondPartnerHelp`.
Future<void> handleRespondPartnerHelp(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  MessagingService? messaging,
  PartnerHelpService? service,
  DateTime? now,
}) async {
  if (req.method != 'POST') {
    res.status(405).json({
      'success': false,
      'error': 'Method Not Allowed. Use POST.',
    });
    return;
  }

  final verification = await verifyBearerIdToken(req.headers, auth: auth);
  final decoded = verification.decodedToken;
  if (!verification.hasToken || decoded == null || decoded.uid.isEmpty) {
    res.status(401).json({
      'success': false,
      'error': 'Unauthorized: Valid Firebase Auth Bearer token required.',
    });
    return;
  }

  final body = req.body is Map
      ? Map<String, dynamic>.from(req.body as Map)
      : <String, dynamic>{};

  final familyId = (body['familyId'] as String?)?.trim() ?? '';
  final requestId = (body['requestId'] as String?)?.trim() ?? '';
  final action = (body['action'] as String?)?.trim() ?? '';

  try {
    final firestoreDb = db ?? getFirebaseAdminDb();
    MessagingService? msgService = messaging;
    if (msgService == null && service == null) {
      try {
        msgService = getFirebaseAdminMessaging();
      } catch (e) {
        logWarn('FCM messaging unavailable; proceeding without push: $e');
      }
    }

    final helpService =
        service ?? PartnerHelpService(firestoreDb, messaging: msgService);

    final result = await helpService.respondHelp(
      callerUid: decoded.uid,
      familyId: familyId,
      requestId: requestId,
      action: action,
      now: now,
    );

    res.status(result.statusCode).json(result.toJson());
  } catch (error) {
    logError('Error executing respondPartnerHelp:', error);
    res.status(500).json({
      'success': false,
      'error': error.toString().replaceFirst('Exception: ', ''),
    });
  }
}
