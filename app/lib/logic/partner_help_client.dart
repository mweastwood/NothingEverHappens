import 'dart:async';
import 'dart:convert';

import 'package:core/core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import 'app_logger.dart';
import 'error_handler.dart';

export 'package:core/core.dart'
    show
        PartnerAvailabilityCalculator,
        PartnerAvailabilitySummary,
        PartnerHelpReason,
        PartnerHelpRequest,
        PartnerHelpStatus;

/// Typed client response from `/requestPartnerHelp` or `/respondPartnerHelp`.
class PartnerHelpClientResponse {
  final bool success;
  final int statusCode;
  final String? error;
  final PartnerHelpRequest? request;
  final int pushSentCount;
  final bool alreadyPending;

  const PartnerHelpClientResponse({
    required this.success,
    required this.statusCode,
    this.error,
    this.request,
    this.pushSentCount = 0,
    this.alreadyPending = false,
  });
}

/// Authenticated HTTPS client for the `requestPartnerHelp` and
/// `respondPartnerHelp` Cloud Functions.
class PartnerHelpClient {
  final http.Client _httpClient;
  final FirebaseAuth? _auth;
  final String? _baseUrl;
  final AppLogger? _logger;
  final ErrorHandler? _errorHandler;

  PartnerHelpClient({
    http.Client? httpClient,
    FirebaseAuth? auth,
    String? baseUrl,
    AppLogger? logger,
    ErrorHandler? errorHandler,
  }) : _httpClient = httpClient ?? http.Client(),
       _auth = auth,
       _baseUrl = baseUrl,
       _logger = logger,
       _errorHandler = errorHandler;

  String resolveEndpointUrl(String functionName) {
    final customUrl = _baseUrl;
    if (customUrl != null && customUrl.isNotEmpty) {
      final base = customUrl.endsWith('/')
          ? customUrl.substring(0, customUrl.length - 1)
          : customUrl;
      return '$base/$functionName';
    }

    String projectId = 'nothing-ever-happens-dev';
    try {
      if (Firebase.apps.isNotEmpty) {
        projectId = Firebase.app().options.projectId;
      }
    } catch (_) {}

    return 'https://us-central1-$projectId.cloudfunctions.net/$functionName';
  }

  Future<PartnerHelpClientResponse> requestPartnerHelp({
    required String familyId,
    required String instanceId,
    required String scheduleId,
    required String targetUserId,
    required String taskTitle,
    String? taskDescription,
    required CivilDay scheduledDate,
    int? estimatedDurationMinutes,
    bool isFamilyTask = true,
    PartnerHelpReason reason = PartnerHelpReason.runningBehind,
    String? note,
  }) {
    final body = <String, dynamic>{
      'familyId': familyId,
      'instanceId': instanceId,
      'scheduleId': scheduleId,
      'targetUserId': targetUserId,
      'taskTitle': taskTitle,
      if (taskDescription != null && taskDescription.isNotEmpty)
        'taskDescription': taskDescription,
      'scheduledDate': scheduledDate.toJson(),
      'estimatedDurationMinutes': ?estimatedDurationMinutes,
      'isFamilyTask': isFamilyTask,
      'reason': reason.toJson(),
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
    };
    return _postJson('requestPartnerHelp', body);
  }

  Future<PartnerHelpClientResponse> respondPartnerHelp({
    required String familyId,
    required String requestId,
    required String action,
  }) {
    return _postJson('respondPartnerHelp', {
      'familyId': familyId,
      'requestId': requestId,
      'action': action,
    });
  }

  Future<PartnerHelpClientResponse> _postJson(
    String functionName,
    Map<String, dynamic> bodyMap,
  ) async {
    try {
      User? user;
      if (_auth != null) {
        user = _auth.currentUser;
      } else {
        try {
          user = FirebaseAuth.instance.currentUser;
        } catch (_) {}
      }

      if (user == null) {
        return const PartnerHelpClientResponse(
          success: false,
          statusCode: 401,
          error: 'User not authenticated.',
        );
      }

      final idToken = await user.getIdToken();
      if (idToken == null || idToken.isEmpty) {
        return const PartnerHelpClientResponse(
          success: false,
          statusCode: 401,
          error: 'Unable to acquire Firebase ID token.',
        );
      }

      final url = resolveEndpointUrl(functionName);
      final encodedBody = jsonEncode(bodyMap);

      var response = await _httpClient
          .post(
            Uri.parse(url),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $idToken',
            },
            body: encodedBody,
          )
          .timeout(const Duration(seconds: 15));

      if (response.statusCode == 401) {
        final refreshed = await user.getIdToken(true);
        if (refreshed != null && refreshed.isNotEmpty) {
          response = await _httpClient
              .post(
                Uri.parse(url),
                headers: {
                  'Content-Type': 'application/json',
                  'Authorization': 'Bearer $refreshed',
                },
                body: encodedBody,
              )
              .timeout(const Duration(seconds: 15));
        }
      }

      Map<String, dynamic> decoded = const {};
      try {
        final raw = jsonDecode(response.body);
        if (raw is Map) {
          decoded = Map<String, dynamic>.from(raw);
        }
      } catch (_) {}

      final ok = response.statusCode >= 200 && response.statusCode < 300;
      PartnerHelpRequest? parsedRequest;
      if (decoded['request'] is Map) {
        try {
          parsedRequest = PartnerHelpRequest.fromMap(
            Map<String, dynamic>.from(decoded['request'] as Map),
          );
        } catch (_) {}
      }

      return PartnerHelpClientResponse(
        success: ok && (decoded['success'] as bool? ?? ok),
        statusCode: response.statusCode,
        error: decoded['error'] as String?,
        request: parsedRequest,
        pushSentCount: (decoded['pushSentCount'] as num?)?.toInt() ?? 0,
        alreadyPending: decoded['alreadyPending'] as bool? ?? false,
      );
    } catch (e, st) {
      _logger?.error(
        'partner_help',
        'Exception calling $functionName',
        error: e,
        stackTrace: st,
      );
      _errorHandler?.report(e, stackTrace: st);
      return PartnerHelpClientResponse(
        success: false,
        statusCode: 0,
        error: e.toString(),
      );
    }
  }

  void dispose() {
    _httpClient.close();
  }
}

final Provider<PartnerHelpClient> partnerHelpClientProvider =
    Provider<PartnerHelpClient>((ref) {
      FirebaseAuth? auth;
      try {
        if (Firebase.apps.isNotEmpty) {
          auth = FirebaseAuth.instance;
        }
      } catch (_) {}

      final client = PartnerHelpClient(
        auth: auth,
        logger: ref.watch(appLoggerProvider),
        errorHandler: ref.read(errorHandlerProvider),
      );
      ref.onDispose(() => client.dispose());
      return client;
    });
