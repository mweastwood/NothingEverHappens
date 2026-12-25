import 'package:core/core.dart';

import '../interop/firebase_admin.dart';
import '../interop/firebase_functions.dart';
import '../interop/node_interop.dart';
import '../services/day_plan_api_service.dart';
import 'auth_helpers.dart';

({int? value, String? error}) _parseStrictOptionalInt(
  dynamic raw,
  String fieldName,
) {
  if (raw == null) return (value: null, error: null);
  if (raw is int) return (value: raw, error: null);
  if (raw is num) {
    if (!raw.isFinite || raw.truncateToDouble() != raw.toDouble()) {
      return (value: null, error: '$fieldName must be an integer.');
    }
    return (value: raw.toInt(), error: null);
  }
  if (raw is String) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return (value: null, error: null);
    final parsed = int.tryParse(trimmed);
    if (parsed == null) {
      return (value: null, error: '$fieldName must be a valid integer.');
    }
    return (value: parsed, error: null);
  }
  return (value: null, error: '$fieldName must be an integer.');
}

({bool? value, String? error}) _parseStrictOptionalBool(
  dynamic raw,
  String fieldName,
) {
  if (raw == null) return (value: null, error: null);
  if (raw is bool) return (value: raw, error: null);
  if (raw is String) {
    final lower = raw.trim().toLowerCase();
    if (lower.isEmpty) return (value: null, error: null);
    if (lower == 'true' || lower == '1') return (value: true, error: null);
    if (lower == 'false' || lower == '0') return (value: false, error: null);
  }
  return (value: null, error: '$fieldName must be a boolean.');
}

({String? value, String? error}) _parseStrictOptionalString(
  dynamic raw,
  String fieldName,
) {
  if (raw == null) return (value: null, error: null);
  if (raw is! String) {
    return (value: null, error: '$fieldName must be a string.');
  }
  final trimmed = raw.trim();
  return (value: trimmed.isEmpty ? null : trimmed, error: null);
}

({CivilDay? day, String? error}) _parseOptionalDay(dynamic rawDate) {
  if (rawDate == null) return (day: null, error: null);
  if (rawDate is String) {
    final trimmed = rawDate.trim();
    if (trimmed.isEmpty) return (day: null, error: null);
    final parsed = CivilDay.tryParse(trimmed);
    if (parsed == null) {
      return (
        day: null,
        error: 'Invalid date format "$trimmed". Expected YYYY-MM-DD.',
      );
    }
    return (day: parsed, error: null);
  }
  if (rawDate is Map) {
    try {
      return (
        day: CivilDay.fromJson(Map<String, dynamic>.from(rawDate)),
        error: null,
      );
    } catch (_) {
      return (day: null, error: 'Invalid date object.');
    }
  }
  return (day: null, error: 'Invalid date value.');
}

/// HTTP endpoint handler for `GET /dayPlan` (also accepts `POST` with JSON body).
Future<void> handleGetDayPlan(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  DayPlanApiService? service,
  DateTime? now,
}) async {
  if (req.method != 'GET' && req.method != 'POST') {
    res.status(405).json({
      'success': false,
      'error': 'Method Not Allowed. Use GET or POST.',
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
      : const <String, dynamic>{};
  final params = <String, dynamic>{...req.query, ...body};

  final parsedDay = _parseOptionalDay(params['date'] ?? params['day']);
  if (parsedDay.error != null) {
    res.status(400).json({'success': false, 'error': parsedDay.error});
    return;
  }

  final tzParsed = _parseStrictOptionalInt(
    params['tzOffsetMinutes'] ?? params['timeZoneOffsetMinutes'],
    'tzOffsetMinutes',
  );
  if (tzParsed.error != null) {
    res.status(400).json({'success': false, 'error': tzParsed.error});
    return;
  }

  final nowMinuteParsed = _parseStrictOptionalInt(
    params['nowMinuteOfDay'],
    'nowMinuteOfDay',
  );
  if (nowMinuteParsed.error != null) {
    res.status(400).json({'success': false, 'error': nowMinuteParsed.error});
    return;
  }

  final maxUpNextParsed = _parseStrictOptionalInt(
    params['maxUpNext'],
    'maxUpNext',
  );
  if (maxUpNextParsed.error != null) {
    res.status(400).json({'success': false, 'error': maxUpNextParsed.error});
    return;
  }
  final maxUpNext = (maxUpNextParsed.value ?? 3).clamp(1, 10);

  try {
    final firestoreDb = db ?? getFirebaseAdminDb();
    final apiService = service ?? DayPlanApiService(firestoreDb);

    final result = await apiService.getDayPlan(
      callerUid: decoded.uid,
      day: parsedDay.day,
      tzOffsetMinutes: tzParsed.value,
      nowMinuteOfDay: nowMinuteParsed.value,
      now: now,
      maxUpNext: maxUpNext,
    );

    res.status(result.statusCode).json(result.toJson());
  } catch (error) {
    logError('Error executing dayPlan:', error);
    res.status(500).json({
      'success': false,
      'error': error.toString().replaceFirst('Exception: ', ''),
    });
  }
}

/// HTTP endpoint handler for `POST /completeTask`.
Future<void> handleCompleteTask(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  DayPlanApiService? service,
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
      : const <String, dynamic>{};

  final instanceIdParsed = _parseStrictOptionalString(
    body['instanceId'],
    'instanceId',
  );
  if (instanceIdParsed.error != null) {
    res.status(400).json({'success': false, 'error': instanceIdParsed.error});
    return;
  }

  final uncompleteParsed = _parseStrictOptionalBool(
    body['uncomplete'],
    'uncomplete',
  );
  if (uncompleteParsed.error != null) {
    res.status(400).json({'success': false, 'error': uncompleteParsed.error});
    return;
  }

  final parsedDay = _parseOptionalDay(body['date'] ?? body['day']);
  if (parsedDay.error != null) {
    res.status(400).json({'success': false, 'error': parsedDay.error});
    return;
  }

  final tzParsed = _parseStrictOptionalInt(
    body['tzOffsetMinutes'] ?? body['timeZoneOffsetMinutes'],
    'tzOffsetMinutes',
  );
  if (tzParsed.error != null) {
    res.status(400).json({'success': false, 'error': tzParsed.error});
    return;
  }

  final nowMinuteParsed = _parseStrictOptionalInt(
    body['nowMinuteOfDay'],
    'nowMinuteOfDay',
  );
  if (nowMinuteParsed.error != null) {
    res.status(400).json({'success': false, 'error': nowMinuteParsed.error});
    return;
  }

  final platformParsed = _parseStrictOptionalString(
    body['platform'],
    'platform',
  );
  if (platformParsed.error != null) {
    res.status(400).json({'success': false, 'error': platformParsed.error});
    return;
  }

  try {
    final firestoreDb = db ?? getFirebaseAdminDb();
    final apiService = service ?? DayPlanApiService(firestoreDb);

    final result = await apiService.completeTask(
      callerUid: decoded.uid,
      instanceId: instanceIdParsed.value ?? '',
      uncomplete: uncompleteParsed.value ?? false,
      day: parsedDay.day,
      tzOffsetMinutes: tzParsed.value,
      nowMinuteOfDay: nowMinuteParsed.value,
      now: now,
      platform: platformParsed.value ?? 'wear_os',
    );

    res.status(result.statusCode).json(result.toJson());
  } catch (error) {
    logError('Error executing completeTask:', error);
    res.status(500).json({
      'success': false,
      'error': error.toString().replaceFirst('Exception: ', ''),
    });
  }
}

/// HTTP endpoint handler for `POST /replanDay`.
///
/// Confirm-first by default (`apply: false`): computes the proposed adjustments
/// without mutating Firestore unless the caller explicitly sends `apply: true`.
Future<void> handleReplanDay(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  DayPlanApiService? service,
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
      : const <String, dynamic>{};

  final parsedDay = _parseOptionalDay(body['date'] ?? body['day']);
  if (parsedDay.error != null) {
    res.status(400).json({'success': false, 'error': parsedDay.error});
    return;
  }

  final delayParsed = _parseStrictOptionalInt(
    body['delayMinutes'],
    'delayMinutes',
  );
  if (delayParsed.error != null) {
    res.status(400).json({'success': false, 'error': delayParsed.error});
    return;
  }

  final busyUntilParsed = _parseStrictOptionalInt(
    body['busyUntilMinute'],
    'busyUntilMinute',
  );
  if (busyUntilParsed.error != null) {
    res.status(400).json({'success': false, 'error': busyUntilParsed.error});
    return;
  }

  final clearNonEssentialsParsed = _parseStrictOptionalBool(
    body['clearNonEssentials'],
    'clearNonEssentials',
  );
  if (clearNonEssentialsParsed.error != null) {
    res.status(400).json({
      'success': false,
      'error': clearNonEssentialsParsed.error,
    });
    return;
  }

  final applyParsed = _parseStrictOptionalBool(body['apply'], 'apply');
  if (applyParsed.error != null) {
    res.status(400).json({'success': false, 'error': applyParsed.error});
    return;
  }

  final tzParsed = _parseStrictOptionalInt(
    body['tzOffsetMinutes'] ?? body['timeZoneOffsetMinutes'],
    'tzOffsetMinutes',
  );
  if (tzParsed.error != null) {
    res.status(400).json({'success': false, 'error': tzParsed.error});
    return;
  }

  final nowMinuteParsed = _parseStrictOptionalInt(
    body['nowMinuteOfDay'],
    'nowMinuteOfDay',
  );
  if (nowMinuteParsed.error != null) {
    res.status(400).json({'success': false, 'error': nowMinuteParsed.error});
    return;
  }

  final platformParsed = _parseStrictOptionalString(
    body['platform'],
    'platform',
  );
  if (platformParsed.error != null) {
    res.status(400).json({'success': false, 'error': platformParsed.error});
    return;
  }

  List<String>? selectedChangeIds;
  if (body.containsKey('selectedChangeIds') &&
      body['selectedChangeIds'] != null) {
    final rawSelected = body['selectedChangeIds'];
    if (rawSelected is! List || rawSelected.any((e) => e is! String)) {
      res.status(400).json({
        'success': false,
        'error': 'selectedChangeIds must be an array of strings.',
      });
      return;
    }
    selectedChangeIds = rawSelected.cast<String>().toList();
  }

  try {
    final firestoreDb = db ?? getFirebaseAdminDb();
    final apiService = service ?? DayPlanApiService(firestoreDb);

    final result = await apiService.replanDay(
      callerUid: decoded.uid,
      day: parsedDay.day,
      delayMinutes: delayParsed.value ?? 0,
      busyUntilMinute: busyUntilParsed.value,
      clearNonEssentials: clearNonEssentialsParsed.value ?? false,
      apply: applyParsed.value ?? false,
      selectedChangeIds: selectedChangeIds,
      tzOffsetMinutes: tzParsed.value,
      nowMinuteOfDay: nowMinuteParsed.value,
      now: now,
      platform: platformParsed.value ?? 'wear_os',
    );

    res.status(result.statusCode).json(result.toJson());
  } catch (error) {
    logError('Error executing replanDay:', error);
    res.status(500).json({
      'success': false,
      'error': error.toString().replaceFirst('Exception: ', ''),
    });
  }
}
