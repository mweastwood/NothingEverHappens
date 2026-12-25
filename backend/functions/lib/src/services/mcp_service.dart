import 'dart:convert';
import 'dart:math';

import 'package:core/core.dart';

import '../interop/abstract_admin.dart';
import '../interop/node_interop.dart';
import 'day_plan_api_service.dart';
import 'oauth_service.dart';
import 'partner_help_service.dart';

/// Thrown when an authenticated caller lacks the OAuth scope required for a
/// specific MCP tool or resource operation, allowing the HTTP transport to
/// respond with HTTP 403 + `WWW-Authenticate: Bearer error="insufficient_scope"`.
class McpScopeDeniedException implements Exception {
  final String requiredScope;
  final String message;

  const McpScopeDeniedException(this.requiredScope, this.message);

  @override
  String toString() => message;
}

/// Result of handling a single JSON-RPC 2.0 MCP message.
class McpJsonRpcOutcome {
  final int httpStatus;
  final Map<String, dynamic>? body;

  const McpJsonRpcOutcome({required this.httpStatus, this.body});
}

/// Pure-Dart stateless MCP (Model Context Protocol) JSON-RPC 2.0 server
/// designed for Google Gemini Connected Apps, Gemini CLI, and Antigravity.
///
/// Zero duplicated scheduling logic: delegates directly to shared `core/`
/// [DayPlanSolver], [PartnerAvailabilityCalculator], [DayPlanApiService], and
/// [PartnerHelpService].
class McpService {
  static const String serverName = 'nothing-ever-happens';
  static const String serverVersion = '1.0.0';
  static const List<String> supportedProtocolVersions = [
    '2025-06-18',
    '2025-03-26',
    '2024-11-05',
  ];
  static const String colProposals = 'mcpProposals';
  static const Duration proposalTtl = Duration(minutes: 10);

  static const String serverInstructions =
      'Nothing Ever Happens is a smart family & personal day planner with '
      'hard-protected life blocks (Sleep, Work, School) and soft-protected Fun '
      'blocks. ALWAYS follow confirm-first planning: call preview_replan first '
      'to inspect proposed shifts, punts, skips, or Fun-time borrows, explain '
      'those exact changes to the user, and ONLY call apply_plan_proposal '
      '(passing the returned proposalToken) after the user explicitly confirms. '
      'Never auto-reassign tasks to a partner; ask_partner_for_help sends an '
      'actionable request the partner must accept.';

  final FirestoreDatabase db;
  final DayPlanApiService dayPlanApi;
  final PartnerHelpService partnerHelp;
  final Random _random;

  McpService(
    this.db, {
    DayPlanApiService? dayPlanApi,
    PartnerHelpService? partnerHelp,
    MessagingService? messaging,
    Random? random,
  })  : dayPlanApi = dayPlanApi ?? DayPlanApiService(db),
        partnerHelp =
            partnerHelp ?? PartnerHelpService(db, messaging: messaging),
        _random = random ?? Random.secure();

  /// Dispatches a single JSON-RPC 2.0 request or notification.
  Future<McpJsonRpcOutcome> handleJsonRpc({
    required Map<String, dynamic> request,
    required McpAuthContext auth,
    DateTime? now,
  }) async {
    final jsonrpc = request['jsonrpc'];
    final id = request['id'];
    final method = request['method'];

    if (jsonrpc != '2.0' || method is! String || method.trim().isEmpty) {
      return McpJsonRpcOutcome(
        httpStatus: 200,
        body: _rpcError(id, -32600, 'Invalid JSON-RPC 2.0 Request.'),
      );
    }

    // JSON-RPC 2.0 §4.1: any valid message omitting `id` is a notification and
    // must not receive a JSON-RPC response body (Streamable HTTP -> 202 Accepted).
    if (!request.containsKey('id')) {
      return const McpJsonRpcOutcome(httpStatus: 202);
    }

    final rawParams = request['params'];
    if (rawParams != null && rawParams is! Map) {
      return McpJsonRpcOutcome(
        httpStatus: 200,
        body: _rpcError(id, -32602, 'params must be a JSON object.'),
      );
    }
    final params = rawParams is Map
        ? Map<String, dynamic>.from(rawParams)
        : const <String, dynamic>{};

    try {
      switch (method) {
        case 'initialize':
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, _handleInitialize(params)),
          );
        case 'ping':
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, const <String, dynamic>{}),
          );
        case 'tools/list':
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, {'tools': _toolDefinitions()}),
          );
        case 'tools/call':
          final result = await _handleToolCall(
            params: params,
            auth: auth,
            now: now,
          );
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, result),
          );
        case 'resources/list':
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, {'resources': _resourceDefinitions()}),
          );
        case 'resources/read':
          _requireScope(auth, OAuthService.scopeRead);
          final result = await _handleResourceRead(
            params: params,
            auth: auth,
            now: now,
          );
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, result),
          );
        case 'prompts/list':
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, {'prompts': _promptDefinitions()}),
          );
        case 'prompts/get':
          final result = _handlePromptGet(params);
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcSuccess(id, result),
          );
        default:
          return McpJsonRpcOutcome(
            httpStatus: 200,
            body: _rpcError(id, -32601, 'Method not found: $method'),
          );
      }
    } on McpScopeDeniedException {
      rethrow;
    } on ArgumentError catch (e) {
      return McpJsonRpcOutcome(
        httpStatus: 200,
        body: _rpcError(id, -32602, e.message?.toString() ?? e.toString()),
      );
    } catch (e) {
      logError('MCP method $method failed:', e);
      return McpJsonRpcOutcome(
        httpStatus: 200,
        body: _rpcError(id, -32603, 'Internal server error.'),
      );
    }
  }

  Map<String, dynamic> _handleInitialize(Map<String, dynamic> params) {
    final requestedVersion = _optionalString(params, 'protocolVersion');
    final negotiatedVersion = requestedVersion != null &&
            supportedProtocolVersions.contains(requestedVersion)
        ? requestedVersion
        : supportedProtocolVersions.first;

    return {
      'protocolVersion': negotiatedVersion,
      'capabilities': {
        'tools': {'listChanged': false},
        'resources': {'subscribe': false, 'listChanged': false},
        'prompts': {'listChanged': false},
      },
      'serverInfo': {
        'name': serverName,
        'version': serverVersion,
      },
      'instructions': serverInstructions,
    };
  }

  Future<Map<String, dynamic>> _handleToolCall({
    required Map<String, dynamic> params,
    required McpAuthContext auth,
    DateTime? now,
  }) async {
    final name = _optionalString(params, 'name') ?? '';
    if (name.isEmpty) {
      throw ArgumentError('Tool name is required.');
    }
    final rawArgs = params['arguments'];
    if (rawArgs != null && rawArgs is! Map) {
      throw ArgumentError('Tool arguments must be a JSON object.');
    }
    final args = rawArgs is Map
        ? Map<String, dynamic>.from(rawArgs)
        : const <String, dynamic>{};

    switch (name) {
      case 'get_day_plan':
        _requireScope(auth, OAuthService.scopeRead);
        return _toolGetDayPlan(args, auth, now: now);
      case 'list_tasks':
        _requireScope(auth, OAuthService.scopeRead);
        return _toolListTasks(args, auth, now: now);
      case 'get_time_blocks':
        _requireScope(auth, OAuthService.scopeRead);
        return _toolGetTimeBlocks(args, auth, now: now);
      case 'get_partner_availability':
        _requireScope(auth, OAuthService.scopeRead);
        return _toolGetPartnerAvailability(args, auth, now: now);
      case 'list_help_requests':
        _requireScope(auth, OAuthService.scopeRead);
        return _toolListHelpRequests(args, auth);
      case 'preview_replan':
        _requireScope(auth, OAuthService.scopeRead);
        return _toolPreviewReplan(args, auth, now: now);
      case 'apply_plan_proposal':
        _requireScope(auth, OAuthService.scopeWrite);
        return _toolApplyPlanProposal(args, auth, now: now);
      case 'complete_task':
        _requireScope(auth, OAuthService.scopeWrite);
        return _toolSetTaskCompletion(args, auth, uncomplete: false, now: now);
      case 'uncomplete_task':
        _requireScope(auth, OAuthService.scopeWrite);
        return _toolSetTaskCompletion(args, auth, uncomplete: true, now: now);
      case 'create_task':
        _requireScope(auth, OAuthService.scopeWrite);
        return _toolCreateTask(args, auth, now: now);
      case 'set_day_block_override':
        _requireScope(auth, OAuthService.scopeWrite);
        return _toolSetDayBlockOverride(args, auth, now: now);
      case 'ask_partner_for_help':
        _requireScope(auth, OAuthService.scopePartnerHelp);
        return _toolAskPartnerForHelp(args, auth, now: now);
      case 'respond_partner_help':
        _requireScope(auth, OAuthService.scopePartnerHelp);
        return _toolRespondPartnerHelp(args, auth, now: now);
      default:
        throw ArgumentError('Unknown tool: $name');
    }
  }

  // ---------------------------------------------------------------------------
  // Read Tools
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _toolGetDayPlan(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final day = _parseOptionalDay(args['date']);
    final tzOffset = _parseOptionalInt(args['tzOffsetMinutes']);
    final nowMinute = _parseOptionalInt(args['nowMinuteOfDay']);

    final result = await dayPlanApi.getDayPlan(
      callerUid: auth.uid,
      day: day,
      tzOffsetMinutes: tzOffset,
      nowMinuteOfDay: nowMinute,
      now: now,
      maxUpNext: 10,
    );
    if (!result.success) {
      return _toolError(result.error ?? 'Failed to compute day plan.');
    }
    return _toolJson({
      'snapshot': result.snapshot?.toJson(),
      'plan': result.plan,
    });
  }

  Future<Map<String, dynamic>> _toolListTasks(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final filterDay = _parseOptionalDay(args['date']);
    final statusFilter = _optionalString(args, 'status')?.toLowerCase();
    if (statusFilter != null &&
        statusFilter.isNotEmpty &&
        const {'all', 'pending', 'completed', 'skipped'}
                .contains(statusFilter) ==
            false) {
      return _toolError(
        'Invalid status "$statusFilter". Supported: pending, completed, skipped, all.',
      );
    }
    final includeFamily =
        args['includeFamily'] is bool ? args['includeFamily'] as bool : true;

    final userDoc = await db.collection('users').doc(auth.uid).get();
    final familyId = await _verifiedFamilyId(auth.uid, userDoc.data());

    final tasks = <Map<String, dynamic>>[];

    Future<void> collect(CollectionReference ref,
        {required bool isFamily}) async {
      final snap = await ref.get();
      for (final doc in snap.docs) {
        final raw = doc.data();
        if (raw == null) continue;
        try {
          final copy = Map<String, dynamic>.from(raw);
          copy['id'] ??= doc.id;
          copy['isFamily'] = isFamily;
          final inst = TaskInstance.fromMap(copy, id: doc.id);
          if (filterDay != null && inst.scheduledDate != filterDay) continue;
          if (isFamily &&
              inst.assignedUserId != null &&
              inst.assignedUserId!.isNotEmpty &&
              inst.assignedUserId != auth.uid) {
            continue;
          }
          // Respect per-user completion for FamilyCompletionMode.individual tasks.
          final effectiveStatus = (inst.status == TaskStatus.pending &&
                  inst.isCompletedForUser(auth.uid))
              ? TaskStatus.completed
              : inst.status;
          if (statusFilter != null &&
              statusFilter.isNotEmpty &&
              statusFilter != 'all' &&
              effectiveStatus.name != statusFilter) {
            continue;
          }
          tasks.add({
            'instanceId': inst.id,
            'scheduleId': inst.scheduleId,
            'title': inst.title,
            'description': inst.description,
            'scheduledDate': inst.scheduledDate.toIso8601String(),
            if (inst.originalScheduledDate != null)
              'originalScheduledDate':
                  inst.originalScheduledDate!.toIso8601String(),
            'status': effectiveStatus.name,
            'priority': inst.priority.name,
            'isFamily': inst.isFamily,
            if (inst.assignedUserId != null)
              'assignedUserId': inst.assignedUserId,
            if (inst.plannedStartMinute != null)
              'plannedStartMinute': inst.plannedStartMinute,
            if (inst.plannedEndMinute != null)
              'plannedEndMinute': inst.plannedEndMinute,
          });
        } catch (_) {}
      }
    }

    await collect(
      db.collection('users').doc(auth.uid).collection('instances'),
      isFamily: false,
    );
    if (includeFamily && familyId != null) {
      await collect(
        db.collection('families').doc(familyId).collection('instances'),
        isFamily: true,
      );
    }

    tasks.sort((a, b) {
      final dayCmp = (a['scheduledDate'] as String)
          .compareTo(b['scheduledDate'] as String);
      if (dayCmp != 0) return dayCmp;
      return (a['title'] as String).compareTo(b['title'] as String);
    });

    return _toolJson({
      'count': tasks.length,
      if (filterDay != null) 'date': filterDay.toIso8601String(),
      'tasks': tasks,
    });
  }

  Future<Map<String, dynamic>> _toolGetTimeBlocks(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final day = _parseOptionalDay(args['date']);
    final explicitTz = _parseOptionalInt(args['tzOffsetMinutes']);
    if (explicitTz != null && (explicitTz < -840 || explicitTz > 840)) {
      return _toolError('tzOffsetMinutes must be between -840 and 840.');
    }

    final userSnap = await db.collection('users').doc(auth.uid).get();
    final tzOffset = explicitTz ??
        (userSnap.data()?['timeZoneOffsetMinutes'] as num?)?.toInt() ??
        0;
    final localNow =
        effectiveNow.add(Duration(minutes: tzOffset.clamp(-840, 840)));
    final localToday = CivilDay(
      year: localNow.year,
      month: localNow.month,
      day: localNow.day,
    );

    final settingsSnap = await db
        .collection('users')
        .doc(auth.uid)
        .collection('settings')
        .doc('agile')
        .get();
    final settings = settingsSnap.exists && settingsSnap.data() != null
        ? UserSettings.fromJson(
            Map<String, dynamic>.from(settingsSnap.data()!),
            now: effectiveNow,
          )
        : const UserSettings(hoursAvailable: 8.0);

    final targetDay = day ?? localToday;
    final activeForDay = settings.getTimeBlocksForDate(targetDay);
    final resolved = settings.resolveDayIntervals(targetDay);

    return _toolJson({
      'date': targetDay.toIso8601String(),
      'hoursAvailable': settings.hoursAvailable,
      'planningBufferRatio': settings.planningBufferRatio,
      'hasDateOverride': settings.dailyBlockOverrides
              ?.containsKey(targetDay.toIso8601String()) ??
          false,
      'blocks': activeForDay.map((b) => b.toJson()).toList(),
      'openWindows': resolved.openWithoutSoft
          .map((i) => {'startMinute': i.startMinute, 'endMinute': i.endMinute})
          .toList(),
      'softProtectedWindows': resolved.softBlocks
          .map((i) => {'startMinute': i.startMinute, 'endMinute': i.endMinute})
          .toList(),
    });
  }

  Future<Map<String, dynamic>> _toolGetPartnerAvailability(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final explicitTz = _parseOptionalInt(args['tzOffsetMinutes']);
    if (explicitTz != null && (explicitTz < -840 || explicitTz > 840)) {
      return _toolError('tzOffsetMinutes must be between -840 and 840.');
    }
    final explicitNowMinute = _parseOptionalInt(args['nowMinuteOfDay']);
    if (explicitNowMinute != null &&
        (explicitNowMinute < 0 || explicitNowMinute >= 1440)) {
      return _toolError('nowMinuteOfDay must be between 0 and 1439.');
    }

    final userSnap = await db.collection('users').doc(auth.uid).get();
    final userData = userSnap.data() ?? const <String, dynamic>{};
    final familyId = await _verifiedFamilyId(auth.uid, userData);
    if (familyId == null) {
      return _toolJson({
        'inFamily': false,
        'partners': const <Map<String, dynamic>>[],
      });
    }

    final familySnap = await db.collection('families').doc(familyId).get();
    final familyData = familySnap.data() ?? const <String, dynamic>{};
    final members = familyData['members'] is Map
        ? Map<String, dynamic>.from(familyData['members'] as Map)
        : const <String, dynamic>{};

    final tzOffset =
        explicitTz ?? (userData['timeZoneOffsetMinutes'] as num?)?.toInt() ?? 0;
    final localNow =
        effectiveNow.add(Duration(minutes: tzOffset.clamp(-840, 840)));
    final today = CivilDay(
      year: localNow.year,
      month: localNow.month,
      day: localNow.day,
    );
    final targetDay = _parseOptionalDay(args['date']) ?? today;
    final nowMinute = targetDay == today
        ? (explicitNowMinute ?? (localNow.hour * 60 + localNow.minute))
        : null;

    final partners = <Map<String, dynamic>>[];
    final partnerIds = members.keys.where((id) => id != auth.uid).toList()
      ..sort();

    for (final partnerId in partnerIds) {
      final memberMeta = members[partnerId];
      final partnerName = _memberName(memberMeta, fallback: 'Partner');
      final partnerSettingsSnap = await db
          .collection('users')
          .doc(partnerId)
          .collection('settings')
          .doc('agile')
          .get();
      final partnerSettings =
          partnerSettingsSnap.exists && partnerSettingsSnap.data() != null
              ? UserSettings.fromJson(
                  Map<String, dynamic>.from(partnerSettingsSnap.data()!),
                  now: effectiveNow,
                )
              : const UserSettings(hoursAvailable: 8.0);

      final summary = PartnerAvailabilityCalculator.compute(
        partnerSettings: partnerSettings,
        day: targetDay,
        nowMinuteOfDay: nowMinute,
      );

      partners.add({
        'userId': partnerId,
        'name': partnerName,
        'role': memberMeta is Map ? memberMeta['role'] : null,
        'date': targetDay.toIso8601String(),
        'hasTimeBlocks': summary.hasTimeBlocks,
        'remainingOpenMinutes': summary.remainingOpenMinutes,
        if (summary.nextFreeStartMinute != null)
          'nextFreeStartMinute': summary.nextFreeStartMinute,
        'isCurrentlyBusy': summary.isCurrentlyBusy,
        if (summary.currentBlockLabel != null)
          'currentBlockLabel': summary.currentBlockLabel,
      });
    }

    return _toolJson({
      'inFamily': true,
      'familyId': familyId,
      'date': targetDay.toIso8601String(),
      'partners': partners,
    });
  }

  Future<Map<String, dynamic>> _toolListHelpRequests(
    Map<String, dynamic> args,
    McpAuthContext auth,
  ) async {
    final direction =
        _optionalString(args, 'direction')?.toLowerCase() ?? 'all';
    if (direction != 'all' &&
        direction != 'incoming' &&
        direction != 'outgoing') {
      return _toolError(
        'Invalid direction "$direction". Supported: incoming, outgoing, all.',
      );
    }
    final userSnap = await db.collection('users').doc(auth.uid).get();
    final familyId = await _verifiedFamilyId(auth.uid, userSnap.data());
    if (familyId == null) {
      return _toolJson({
        'inFamily': false,
        'incoming': const <Map<String, dynamic>>[],
        'outgoing': const <Map<String, dynamic>>[],
      });
    }

    final snap = await db
        .collection('families')
        .doc(familyId)
        .collection('helpRequests')
        .get();

    final incoming = <Map<String, dynamic>>[];
    final outgoing = <Map<String, dynamic>>[];

    for (final doc in snap.docs) {
      final data = doc.data();
      if (data == null) continue;
      try {
        final req = PartnerHelpRequest.fromMap(data, idOverride: doc.id);
        if (!req.isPending) continue;
        final item = {
          'requestId': req.id,
          'familyId': req.familyId,
          'instanceId': req.instanceId,
          'taskTitle': req.taskTitle,
          'scheduledDate': req.scheduledDate.toIso8601String(),
          'requestedByUserId': req.requestedByUserId,
          'requestedByName': req.requestedByName,
          'targetUserId': req.targetUserId,
          'targetUserName': req.targetUserName,
          'reason': req.reason.value,
          if (req.note != null) 'note': req.note,
          'status': req.status.value,
        };
        if (req.targetUserId == auth.uid) incoming.add(item);
        if (req.requestedByUserId == auth.uid) outgoing.add(item);
      } catch (_) {}
    }

    return _toolJson({
      'inFamily': true,
      'familyId': familyId,
      if (direction == 'all' || direction == 'incoming') 'incoming': incoming,
      if (direction == 'all' || direction == 'outgoing') 'outgoing': outgoing,
    });
  }

  // ---------------------------------------------------------------------------
  // Confirm-First Replanning Tools
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _toolPreviewReplan(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final day = _parseOptionalDay(args['date']);
    final delayMinutes = _parseOptionalInt(args['delayMinutes']) ?? 0;
    final busyUntilMinute = _parseOptionalInt(args['busyUntilMinute']);
    final clearNonEssentials = args['lowEnergy'] is bool
        ? args['lowEnergy'] as bool
        : (args['clearNonEssentials'] is bool
            ? args['clearNonEssentials'] as bool
            : false);
    final tzOffset = _parseOptionalInt(args['tzOffsetMinutes']);
    final nowMinute = _parseOptionalInt(args['nowMinuteOfDay']);

    final preview = await dayPlanApi.replanDay(
      callerUid: auth.uid,
      day: day,
      delayMinutes: delayMinutes,
      busyUntilMinute: busyUntilMinute,
      clearNonEssentials: clearNonEssentials,
      apply: false,
      tzOffsetMinutes: tzOffset,
      nowMinuteOfDay: nowMinute,
      now: effectiveNow,
      platform: 'mcp',
    );

    if (!preview.success) {
      return _toolError(preview.error ?? 'Failed to preview replan.');
    }

    final proposal = preview.proposal ?? const <String, dynamic>{};
    final changes = (proposal['changes'] as List<dynamic>? ?? const [])
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();

    // Deduplicate by instanceId (matching DayPlanApiService) and exclude
    // non-actionable overbookedConflict warnings.
    final actionableChanges = <Map<String, dynamic>>[];
    final seenInstanceIds = <String>{};
    for (final c in changes) {
      if (c['type'] == 'overbookedConflict') continue;
      final instanceId = c['instanceId']?.toString() ?? '';
      if (instanceId.isEmpty || !seenInstanceIds.add(instanceId)) continue;
      actionableChanges.add({
        'id': c['id']?.toString() ?? instanceId,
        'type': c['type']?.toString() ?? '',
        'instanceId': instanceId,
        'isFamily': c['isFamily'] == true,
        if (c['targetDay'] != null) 'targetDay': c['targetDay'].toString(),
        if (c['proposedStartMinute'] is num)
          'proposedStartMinute': (c['proposedStartMinute'] as num).toInt(),
        if (c['proposedEndMinute'] is num)
          'proposedEndMinute': (c['proposedEndMinute'] as num).toInt(),
      });
    }

    // Capture settings fingerprint and current updatedAt timestamps for every
    // referenced task so apply_plan_proposal rejects stale proposals cleanly.
    final userDoc = await db.collection('users').doc(auth.uid).get();
    final familyId = await _verifiedFamilyId(auth.uid, userDoc.data());
    final settingsSnap = await db
        .collection('users')
        .doc(auth.uid)
        .collection('settings')
        .doc('agile')
        .get();
    final settingsFingerprint = _settingsFingerprint(
      settingsSnap.exists ? settingsSnap.data() : null,
    );

    final expectedUpdatedAt = <String, String>{};
    final instanceLocations = <String, bool>{};

    for (final change in actionableChanges) {
      final instanceId = change['instanceId'] as String;
      final isFamily = change['isFamily'] == true && familyId != null;
      final ref = isFamily
          ? db
              .collection('families')
              .doc(familyId)
              .collection('instances')
              .doc(instanceId)
          : db
              .collection('users')
              .doc(auth.uid)
              .collection('instances')
              .doc(instanceId);
      final snap = await ref.get();
      if (snap.exists && snap.data() != null) {
        final ts = parseFlexibleDateTime(snap.data()!['updatedAt']);
        expectedUpdatedAt[instanceId] = ts?.toUtc().toIso8601String() ?? '';
        instanceLocations[instanceId] = isFamily;
      }
    }

    String? proposalToken;
    String? expiresAtIso;
    if (actionableChanges.isNotEmpty) {
      proposalToken = 'neh_prop_${_randomToken(24)}';
      final proposalHash = OAuthService.sha256Hex(proposalToken);
      final expiresAt = effectiveNow.add(proposalTtl);
      expiresAtIso = expiresAt.toIso8601String();

      final snapshotDay = preview.snapshot?.day.toIso8601String() ??
          (proposal['day'] as String? ?? '');
      final effectiveTz =
          tzOffset ?? preview.snapshot?.timezoneOffsetMinutes ?? 0;
      final localNow =
          effectiveNow.add(Duration(minutes: effectiveTz.clamp(-840, 840)));
      final effectiveNowMinute =
          nowMinute ?? (localNow.hour * 60 + localNow.minute);

      await db.collection(colProposals).doc(proposalHash).set({
        'uid': auth.uid,
        'familyId': familyId,
        'day': snapshotDay,
        'tzOffsetMinutes': effectiveTz,
        'nowMinuteOfDay': effectiveNowMinute,
        'settingsFingerprint': settingsFingerprint,
        'actionableChangeIds':
            actionableChanges.map((c) => c['id'].toString()).toList(),
        'actionableChanges': actionableChanges,
        'expectedUpdatedAt': expectedUpdatedAt,
        'instanceLocations': instanceLocations,
        'createdAt': effectiveNow.toIso8601String(),
        'expiresAt': expiresAtIso,
        'used': false,
      });
    }

    return _toolJson({
      'confirmFirstRequired': actionableChanges.isNotEmpty,
      if (proposalToken != null) 'proposalToken': proposalToken,
      if (expiresAtIso != null) 'proposalExpiresAt': expiresAtIso,
      'proposal': proposal,
      'previewSnapshot': preview.snapshot?.toJson(),
    });
  }

  Future<Map<String, dynamic>> _toolApplyPlanProposal(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final rawToken = _optionalString(args, 'proposalToken') ?? '';
    if (rawToken.isEmpty) {
      return _toolError(
        'proposalToken is required. Always call preview_replan first and obtain explicit user confirmation before calling apply_plan_proposal.',
      );
    }

    List<String>? selectedChangeIds;
    if (args.containsKey('selectedChangeIds') &&
        args['selectedChangeIds'] != null) {
      final raw = args['selectedChangeIds'];
      if (raw is! List || raw.any((e) => e is! String)) {
        return _toolError('selectedChangeIds must be an array of strings.');
      }
      final cleaned = raw
          .cast<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toSet()
          .toList();
      if (cleaned.isEmpty) {
        return _toolError(
          'selectedChangeIds must be a non-empty subset of previewed change IDs.',
        );
      }
      selectedChangeIds = cleaned;
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final proposalHash = OAuthService.sha256Hex(rawToken);
    final proposalRef = db.collection(colProposals).doc(proposalHash);
    final settingsRef = db
        .collection('users')
        .doc(auth.uid)
        .collection('settings')
        .doc('agile');

    // Single atomic transaction: verify proposal validity, settings fingerprint,
    // selectedChangeIds membership, task updatedAt/status/permissions, then
    // apply the exact previewed changes and mark the proposal consumed together.
    final txOutcome = await db.runTransaction<
        ({
          String? error,
          List<Map<String, dynamic>> previousSnapshots,
          String? day,
          int? tzOffsetMinutes,
          int? nowMinuteOfDay,
        })>((tx) async {
      final snap = await tx.get(proposalRef);
      if (!snap.exists || snap.data() == null) {
        return (
          error:
              'Invalid or unknown proposalToken. Please run preview_replan again.',
          previousSnapshots: const <Map<String, dynamic>>[],
          day: null,
          tzOffsetMinutes: null,
          nowMinuteOfDay: null,
        );
      }
      final data = Map<String, dynamic>.from(snap.data()!);
      if (data['uid'] != auth.uid) {
        return (
          error: 'Forbidden: proposalToken belongs to a different user.',
          previousSnapshots: const <Map<String, dynamic>>[],
          day: null,
          tzOffsetMinutes: null,
          nowMinuteOfDay: null,
        );
      }
      if (data['used'] == true) {
        return (
          error: 'This proposal has already been applied.',
          previousSnapshots: const <Map<String, dynamic>>[],
          day: null,
          tzOffsetMinutes: null,
          nowMinuteOfDay: null,
        );
      }
      final expiresAt = parseFlexibleDateTime(data['expiresAt']);
      if (expiresAt == null || !effectiveNow.isBefore(expiresAt)) {
        return (
          error: 'Proposal expired. Please run preview_replan again.',
          previousSnapshots: const <Map<String, dynamic>>[],
          day: null,
          tzOffsetMinutes: null,
          nowMinuteOfDay: null,
        );
      }

      final storedChanges =
          (data['actionableChanges'] as List<dynamic>? ?? const [])
              .whereType<Map>()
              .map((m) => Map<String, dynamic>.from(m))
              .toList();
      final allowedIds =
          storedChanges.map((c) => c['id']?.toString() ?? '').toSet();

      if (selectedChangeIds != null) {
        final invalidIds =
            selectedChangeIds.where((id) => !allowedIds.contains(id)).toList();
        if (invalidIds.isNotEmpty) {
          return (
            error:
                'Invalid selectedChangeIds (${invalidIds.join(', ')}): must match change IDs returned by preview_replan.',
            previousSnapshots: const <Map<String, dynamic>>[],
            day: null,
            tzOffsetMinutes: null,
            nowMinuteOfDay: null,
          );
        }
      }

      final chosenChanges = selectedChangeIds == null
          ? storedChanges
          : storedChanges
              .where((c) => selectedChangeIds!.contains(c['id']?.toString()))
              .toList();
      if (chosenChanges.isEmpty) {
        return (
          error: 'No actionable previewed changes matched selectedChangeIds.',
          previousSnapshots: const <Map<String, dynamic>>[],
          day: null,
          tzOffsetMinutes: null,
          nowMinuteOfDay: null,
        );
      }

      // 1. Read current UserSettings to guard against time-block/capacity drift.
      final currentSettingsSnap = await tx.get(settingsRef);
      final currentFingerprint = _settingsFingerprint(
        currentSettingsSnap.exists ? currentSettingsSnap.data() : null,
      );
      final storedFingerprint = data['settingsFingerprint'] as String?;
      if (storedFingerprint != null &&
          storedFingerprint != currentFingerprint) {
        return (
          error:
              'Proposal is stale because your schedule settings or time blocks changed since preview. Please run preview_replan again.',
          previousSnapshots: const <Map<String, dynamic>>[],
          day: null,
          tzOffsetMinutes: null,
          nowMinuteOfDay: null,
        );
      }

      // 2. If any chosen change targets a family task, confirm ongoing membership.
      final familyId = data['familyId'] as String?;
      final locMap = data['instanceLocations'] is Map
          ? Map<String, dynamic>.from(data['instanceLocations'] as Map)
          : const <String, dynamic>{};
      final expectedMap = data['expectedUpdatedAt'] is Map
          ? Map<String, dynamic>.from(data['expectedUpdatedAt'] as Map)
          : const <String, dynamic>{};

      final needsFamily = chosenChanges.any((c) {
        final instanceId = c['instanceId']?.toString() ?? '';
        return (locMap[instanceId] == true || c['isFamily'] == true);
      });
      if (needsFamily) {
        if (familyId == null || familyId.isEmpty) {
          return (
            error:
                'Proposal references family tasks but no family was bound. Please run preview_replan again.',
            previousSnapshots: const <Map<String, dynamic>>[],
            day: null,
            tzOffsetMinutes: null,
            nowMinuteOfDay: null,
          );
        }
        final famSnap = await tx.get(db.collection('families').doc(familyId));
        final famData = famSnap.exists ? famSnap.data() : null;
        final members = famData?['members'];
        if (members is! Map || !members.containsKey(auth.uid)) {
          return (
            error:
                'Forbidden: you are no longer a member of the family referenced by this proposal.',
            previousSnapshots: const <Map<String, dynamic>>[],
            day: null,
            tzOffsetMinutes: null,
            nowMinuteOfDay: null,
          );
        }
      }

      // 3. Read & verify every selected instance inside the transaction (all reads before writes).
      final loaded = <({
        Map<String, dynamic> change,
        DocumentReference ref,
        TaskInstance current,
        bool isFamily,
      })>[];

      for (final change in chosenChanges) {
        final instanceId = change['instanceId']?.toString() ?? '';
        final isFamily =
            (locMap[instanceId] == true || change['isFamily'] == true) &&
                familyId != null;
        final instRef = isFamily
            ? db
                .collection('families')
                .doc(familyId)
                .collection('instances')
                .doc(instanceId)
            : db
                .collection('users')
                .doc(auth.uid)
                .collection('instances')
                .doc(instanceId);

        final instSnap = await tx.get(instRef);
        if (!instSnap.exists || instSnap.data() == null) {
          return (
            error:
                'Proposal is stale because task "$instanceId" was removed. Please run preview_replan again.',
            previousSnapshots: const <Map<String, dynamic>>[],
            day: null,
            tzOffsetMinutes: null,
            nowMinuteOfDay: null,
          );
        }

        final expectedTs = expectedMap[instanceId]?.toString() ?? '';
        final currentTs = parseFlexibleDateTime(instSnap.data()!['updatedAt'])
                ?.toUtc()
                .toIso8601String() ??
            '';
        if (currentTs != expectedTs) {
          return (
            error:
                'Proposal is stale because task "$instanceId" changed since preview. Please run preview_replan again.',
            previousSnapshots: const <Map<String, dynamic>>[],
            day: null,
            tzOffsetMinutes: null,
            nowMinuteOfDay: null,
          );
        }

        final raw = Map<String, dynamic>.from(instSnap.data()!);
        raw['id'] ??= instSnap.id;
        raw['isFamily'] = isFamily;
        final current = TaskInstance.fromMap(raw, id: instSnap.id);

        if (current.status != TaskStatus.pending ||
            current.isCompletedForUser(auth.uid)) {
          return (
            error:
                'Proposal is stale because task "$instanceId" is no longer pending. Please run preview_replan again.',
            previousSnapshots: const <Map<String, dynamic>>[],
            day: null,
            tzOffsetMinutes: null,
            nowMinuteOfDay: null,
          );
        }

        if (isFamily) {
          if (current.assignedUserId != null &&
              current.assignedUserId!.isNotEmpty &&
              current.assignedUserId != auth.uid) {
            return (
              error:
                  'Forbidden: family task "$instanceId" is assigned to another member.',
              previousSnapshots: const <Map<String, dynamic>>[],
              day: null,
              tzOffsetMinutes: null,
              nowMinuteOfDay: null,
            );
          }
          if (current.familyCompletionMode == FamilyCompletionMode.individual &&
              (current.assignedUserId == null ||
                  current.assignedUserId!.isEmpty)) {
            return (
              error:
                  'Cannot replan shared individual family task "$instanceId".',
              previousSnapshots: const <Map<String, dynamic>>[],
              day: null,
              tzOffsetMinutes: null,
              nowMinuteOfDay: null,
            );
          }
        }

        loaded.add((
          change: change,
          ref: instRef,
          current: current,
          isFamily: isFamily,
        ));
      }

      // 4. Write phase: commit exact previewed task mutations + consume proposal atomically.
      final snapshots = <Map<String, dynamic>>[];
      for (final entry in loaded) {
        final change = entry.change;
        final current = entry.current;
        final changeType = change['type']?.toString() ?? '';
        final proposedStart = (change['proposedStartMinute'] as num?)?.toInt();
        final proposedEnd = (change['proposedEndMinute'] as num?)?.toInt();

        TaskInstance? updated;
        switch (changeType) {
          case 'punt':
            final targetDay =
                CivilDay.tryParse(change['targetDay']?.toString() ?? '');
            if (targetDay == null) continue;
            updated = current.copyWith(
              isFamily: entry.isFamily,
              scheduledDate: targetDay,
              originalScheduledDate:
                  current.originalScheduledDate ?? current.scheduledDate,
              plannedStartMinute: proposedStart,
              plannedEndMinute: proposedEnd,
              clearPlannedStartMinute: proposedStart == null,
              clearPlannedEndMinute: proposedEnd == null,
              statusReason: InstanceStatusReason.userPunted.value,
              lastModifiedByUserId: auth.uid,
              lastModifiedByPlatform: 'mcp',
              updatedAt: effectiveNow,
            );
            break;
          case 'skip':
            updated = current.copyWith(
              isFamily: entry.isFamily,
              status: TaskStatus.skipped,
              statusReason: InstanceStatusReason.schedulerCapacityLimit.value,
              lastModifiedByUserId: auth.uid,
              lastModifiedByPlatform: 'mcp',
              updatedAt: effectiveNow,
            );
            break;
          case 'borrowFun':
          case 'shift':
            if (proposedStart == null || proposedEnd == null) continue;
            updated = current.copyWith(
              isFamily: entry.isFamily,
              plannedStartMinute: proposedStart,
              plannedEndMinute: proposedEnd,
              statusReason: InstanceStatusReason.userModified.value,
              lastModifiedByUserId: auth.uid,
              lastModifiedByPlatform: 'mcp',
              updatedAt: effectiveNow,
            );
            break;
          default:
            continue;
        }

        final prevMap = current.toFirestore();
        prevMap['id'] = current.id;
        snapshots.add(Map<String, dynamic>.from(_toJsonSafe(prevMap) as Map));
        tx.set(entry.ref, updated.toFirestore());
      }

      data['used'] = true;
      data['usedAt'] = effectiveNow.toIso8601String();
      tx.set(proposalRef, data);

      return (
        error: null,
        previousSnapshots: snapshots,
        day: data['day'] as String?,
        tzOffsetMinutes: (data['tzOffsetMinutes'] as num?)?.toInt(),
        nowMinuteOfDay: (data['nowMinuteOfDay'] as num?)?.toInt(),
      );
    });

    if (txOutcome.error != null) {
      return _toolError(txOutcome.error!);
    }

    DayPlanApiResult? refreshed;
    try {
      refreshed = await dayPlanApi.getDayPlan(
        callerUid: auth.uid,
        day: CivilDay.tryParse(txOutcome.day ?? ''),
        tzOffsetMinutes: txOutcome.tzOffsetMinutes,
        nowMinuteOfDay: txOutcome.nowMinuteOfDay,
        now: effectiveNow,
      );
    } catch (_) {}

    return _toolJson({
      'applied': true,
      'appliedCount': txOutcome.previousSnapshots.length,
      'previousSnapshots': txOutcome.previousSnapshots,
      if (refreshed?.snapshot != null)
        'snapshot': refreshed!.snapshot!.toJson(),
    });
  }

  // ---------------------------------------------------------------------------
  // Action Tools
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _toolSetTaskCompletion(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    required bool uncomplete,
    DateTime? now,
  }) async {
    final instanceId = _optionalString(args, 'instanceId') ?? '';
    if (instanceId.isEmpty) {
      return _toolError('instanceId is required.');
    }
    final result = await dayPlanApi.completeTask(
      callerUid: auth.uid,
      instanceId: instanceId,
      uncomplete: uncomplete,
      tzOffsetMinutes: _parseOptionalInt(args['tzOffsetMinutes']),
      now: now,
      platform: 'mcp',
    );
    if (!result.success) {
      return _toolError(result.error ?? 'Failed to update task status.');
    }
    return _toolJson({
      'instanceId': result.instanceId,
      'status': result.taskStatus,
      'isFamily': result.isFamily,
      'snapshot': result.snapshot?.toJson(),
    });
  }

  Future<Map<String, dynamic>> _toolCreateTask(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final title = _optionalString(args, 'title') ?? '';
    if (title.isEmpty) {
      return _toolError('title is required.');
    }
    if (title.length > 200) {
      return _toolError('title must be 200 characters or fewer.');
    }

    final description = _optionalString(args, 'description') ?? '';
    final durationMinutes = _parseOptionalInt(args['durationMinutes']);
    if (durationMinutes != null &&
        (durationMinutes <= 0 || durationMinutes > 1440)) {
      return _toolError('durationMinutes must be between 1 and 1440.');
    }

    final rawPriority = _optionalString(args, 'priority');
    TaskPriority priority = TaskPriority.medium;
    if (rawPriority != null && rawPriority.isNotEmpty) {
      final matched = TaskPriority.values.where((p) => p.name == rawPriority);
      if (matched.isEmpty) {
        return _toolError(
          'Invalid priority "$rawPriority". Supported: ${TaskPriority.values.map((p) => p.name).join(', ')}.',
        );
      }
      priority = matched.first;
    }

    final rawOverbook = _optionalString(args, 'overbookPolicy');
    final overbookPolicy = rawOverbook != null && rawOverbook.isNotEmpty
        ? OverbookPolicy.tryParse(rawOverbook)
        : null;
    if (rawOverbook != null &&
        rawOverbook.isNotEmpty &&
        overbookPolicy == null) {
      return _toolError(
        'Invalid overbookPolicy "$rawOverbook". Supported: punt, skip, mustDo.',
      );
    }

    final isFamily = args['isFamily'] == true;
    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final userSnap = await db.collection('users').doc(auth.uid).get();
    final userData = userSnap.data() ?? const <String, dynamic>{};
    final tzOffset = _parseOptionalInt(args['tzOffsetMinutes']) ??
        (userData['timeZoneOffsetMinutes'] as num?)?.toInt() ??
        0;
    final localNow =
        effectiveNow.add(Duration(minutes: tzOffset.clamp(-840, 840)));
    final scheduledDate = _parseOptionalDay(args['scheduledDate']) ??
        CivilDay(year: localNow.year, month: localNow.month, day: localNow.day);

    String? familyId;
    if (isFamily) {
      familyId = await _verifiedFamilyId(auth.uid, userData);
      if (familyId == null) {
        return _toolError(
            'Cannot create a family task: user is not in a family.');
      }
      final famSnap = await db.collection('families').doc(familyId).get();
      final members = famSnap.data()?['members'];
      final memberRole = members is Map && members[auth.uid] is Map
          ? members[auth.uid]['role']
          : null;
      if (memberRole != 'parent') {
        return _toolError(
          'Forbidden: Only family parents may create family tasks.',
        );
      }
    }

    final scheduleId = 'S-mcp-${_randomToken(12)}';
    final ruleId = 'R-mcp-${_randomToken(12)}';
    final instanceId = 'I-mcp-${_randomToken(12)}';

    const startTime = RelativeTime(dayOffset: 0, hour: 8, minute: 0);
    const dueTime = RelativeTime(dayOffset: 0, hour: 21, minute: 0);

    final rule = OneOffSchedule(
      id: ruleId,
      date: scheduledDate,
      startRelativeTime: startTime,
      dueRelativeTime: dueTime,
    );
    final schedule = TaskSchedule(
      id: scheduleId,
      title: title,
      description: description,
      priority: priority,
      estimatedDuration:
          durationMinutes != null ? Duration(minutes: durationMinutes) : null,
      overbookPolicy: overbookPolicy,
      isFamily: isFamily,
      schedules: [rule],
      lastSpawnedDate: scheduledDate,
      updatedAt: effectiveNow,
    );
    final instance = TaskInstance(
      id: instanceId,
      scheduleId: scheduleId,
      ruleId: ruleId,
      title: title,
      description: description,
      scheduledDate: scheduledDate,
      startRelativeTime: startTime,
      dueRelativeTime: dueTime,
      isFamily: isFamily,
      priority: priority,
      status: TaskStatus.pending,
      lastModifiedByUserId: auth.uid,
      lastModifiedByPlatform: 'mcp',
      updatedAt: effectiveNow,
    );

    final tasksCol = isFamily
        ? db.collection('families').doc(familyId!).collection('tasks')
        : db.collection('users').doc(auth.uid).collection('tasks');
    final instancesCol = isFamily
        ? db.collection('families').doc(familyId!).collection('instances')
        : db.collection('users').doc(auth.uid).collection('instances');

    await db.runTransaction<void>((tx) async {
      tx.set(tasksCol.doc(scheduleId), schedule.toFirestore());
      tx.set(instancesCol.doc(instanceId), instance.toFirestore());
    });

    return _toolJson({
      'created': true,
      'scheduleId': scheduleId,
      'instanceId': instanceId,
      'title': title,
      'scheduledDate': scheduledDate.toIso8601String(),
      'isFamily': isFamily,
      'priority': priority.name,
      'overbookPolicy': schedule.effectiveOverbookPolicy.toJson(),
    });
  }

  Future<Map<String, dynamic>> _toolSetDayBlockOverride(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final day = _parseOptionalDay(args['date']);
    if (day == null) {
      return _toolError('date (YYYY-MM-DD) is required.');
    }

    final mode = (_optionalString(args, 'mode') ?? 'merge').toLowerCase();
    if (mode != 'merge' && mode != 'replace') {
      return _toolError('Invalid mode "$mode". Supported: merge, replace.');
    }

    final rawBlocks = args['blocks'];
    if (rawBlocks is! List) {
      return _toolError('blocks must be an array of DailyTimeBlock objects.');
    }
    if (rawBlocks.length > 32) {
      return _toolError('At most 32 time blocks may be specified per day.');
    }

    final validCategories = {
      for (final c in TimeBlockCategory.values) c.name: c,
    };
    final validProtections = {
      for (final p in TimeBlockProtection.values) p.name: p,
    };

    final parsedBlocks = <DailyTimeBlock>[];
    for (var i = 0; i < rawBlocks.length; i++) {
      final item = rawBlocks[i];
      if (item is! Map) {
        return _toolError('blocks[$i] must be an object.');
      }
      final map = Map<String, dynamic>.from(item);
      final label = _optionalString(map, 'label') ?? '';
      final startMinute = _parseOptionalInt(map['startMinute']);
      final endMinute = _parseOptionalInt(map['endMinute']);
      if (label.isEmpty || startMinute == null || endMinute == null) {
        return _toolError(
          'blocks[$i] requires label, startMinute (0..1439), and endMinute (1..1440).',
        );
      }
      if (label.length > 80) {
        return _toolError('blocks[$i].label must be 80 characters or fewer.');
      }
      if (startMinute < 0 ||
          startMinute >= 1440 ||
          endMinute <= 0 ||
          endMinute > 1440 ||
          startMinute == endMinute) {
        return _toolError(
          'blocks[$i] has invalid minute range ($startMinute..$endMinute).',
        );
      }

      final rawCategory = _optionalString(map, 'category');
      TimeBlockCategory category = TimeBlockCategory.custom;
      if (rawCategory != null && rawCategory.isNotEmpty) {
        final matched = validCategories[rawCategory];
        if (matched == null) {
          return _toolError(
            'blocks[$i] has invalid category "$rawCategory". Supported: ${validCategories.keys.join(', ')}.',
          );
        }
        category = matched;
      }

      final rawProtection = _optionalString(map, 'protection');
      TimeBlockProtection protection = category.defaultProtection;
      if (rawProtection != null && rawProtection.isNotEmpty) {
        final matched = validProtections[rawProtection];
        if (matched == null) {
          return _toolError(
            'blocks[$i] has invalid protection "$rawProtection". Supported: hard, soft.',
          );
        }
        protection = matched;
      }

      final rawId = _optionalString(map, 'id');
      parsedBlocks.add(
        DailyTimeBlock(
          id: (rawId != null && rawId.isNotEmpty)
              ? rawId
              : 'override-${day.toIso8601String()}-$i',
          label: label,
          category: category,
          protection: protection,
          startMinute: startMinute,
          endMinute: endMinute,
          enabled: map['enabled'] is bool ? map['enabled'] as bool : true,
        ),
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final settingsRef = db
        .collection('users')
        .doc(auth.uid)
        .collection('settings')
        .doc('agile');

    final dateKey = day.toIso8601String();
    late List<DailyTimeBlock> savedBlocks;
    await db.runTransaction<void>((tx) async {
      final snap = await tx.get(settingsRef);
      final current = snap.exists && snap.data() != null
          ? UserSettings.fromJson(
              Map<String, dynamic>.from(snap.data()!),
              now: effectiveNow,
            )
          : const UserSettings(hoursAvailable: 8.0);

      final nextOverrides = Map<String, List<DailyTimeBlock>>.from(
        current.dailyBlockOverrides ?? const {},
      );
      if (parsedBlocks.isEmpty) {
        nextOverrides.remove(dateKey);
        savedBlocks = current.getTimeBlocksForDate(day);
      } else if (mode == 'merge') {
        final merged = List<DailyTimeBlock>.from(
          current.getTimeBlocksForDate(day),
        );
        for (final incoming in parsedBlocks) {
          final existingIdx = merged.indexWhere((b) => b.id == incoming.id);
          if (existingIdx >= 0) {
            merged[existingIdx] = incoming;
          } else {
            merged.add(incoming);
          }
        }
        if (merged.length > 32) {
          throw ArgumentError(
            'Merged time blocks exceed maximum of 32 blocks per day.',
          );
        }
        nextOverrides[dateKey] = merged;
        savedBlocks = merged;
      } else {
        nextOverrides[dateKey] = parsedBlocks;
        savedBlocks = parsedBlocks;
      }

      final updated = current.copyWith(dailyBlockOverrides: nextOverrides);
      tx.set(settingsRef, updated.toJson(now: effectiveNow));
    });

    return _toolJson({
      'updated': true,
      'date': dateKey,
      'mode': parsedBlocks.isEmpty ? 'cleared' : mode,
      'blockCount': savedBlocks.length,
      'blocks': savedBlocks.map((b) => b.toJson()).toList(),
    });
  }

  Future<Map<String, dynamic>> _toolAskPartnerForHelp(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final instanceId = _optionalString(args, 'instanceId') ?? '';
    final targetPartnerQuery = _optionalString(args, 'targetPartner') ??
        _optionalString(args, 'targetUserId') ??
        '';
    if (instanceId.isEmpty) {
      return _toolError('instanceId is required.');
    }

    final rawReason = _optionalString(args, 'reason');
    PartnerHelpReason reason = PartnerHelpReason.runningBehind;
    if (rawReason != null && rawReason.isNotEmpty) {
      final matched = PartnerHelpReason.values.where(
        (r) => r.value == rawReason || r.name == rawReason,
      );
      if (matched.isEmpty) {
        return _toolError(
          'Invalid reason "$rawReason". Supported: ${PartnerHelpReason.values.map((r) => r.value).join(', ')}.',
        );
      }
      reason = matched.first;
    }

    final note = _optionalString(args, 'note');

    final userSnap = await db.collection('users').doc(auth.uid).get();
    final familyId = await _verifiedFamilyId(auth.uid, userSnap.data());
    if (familyId == null) {
      return _toolError(
          'Cannot ask partner for help: user is not in a family.');
    }

    final familySnap = await db.collection('families').doc(familyId).get();
    final members = familySnap.data()?['members'] is Map
        ? Map<String, dynamic>.from(familySnap.data()!['members'] as Map)
        : const <String, dynamic>{};

    final partnerMatch = _resolvePartnerUserId(
      members: members,
      callerUid: auth.uid,
      partnerQuery: targetPartnerQuery,
    );
    if (partnerMatch.error != null || partnerMatch.userId == null) {
      return _toolError(
        partnerMatch.error ??
            'Could not match a family partner for "$targetPartnerQuery". Call get_partner_availability to list family members.',
      );
    }

    // Locate task instance to derive authoritative scheduleId & isFamily flag.
    String scheduleId = _optionalString(args, 'scheduleId') ?? '';
    bool? isFamilyTask;
    final famInstSnap = await db
        .collection('families')
        .doc(familyId)
        .collection('instances')
        .doc(instanceId)
        .get();
    if (famInstSnap.exists && famInstSnap.data() != null) {
      scheduleId = famInstSnap.data()!['scheduleId']?.toString() ?? scheduleId;
      isFamilyTask = true;
    } else {
      final persInstSnap = await db
          .collection('users')
          .doc(auth.uid)
          .collection('instances')
          .doc(instanceId)
          .get();
      if (persInstSnap.exists && persInstSnap.data() != null) {
        scheduleId =
            persInstSnap.data()!['scheduleId']?.toString() ?? scheduleId;
        isFamilyTask = false;
      }
    }

    if (scheduleId.isEmpty) {
      return _toolError('Task instance "$instanceId" not found.');
    }

    final result = await partnerHelp.requestHelp(
      callerUid: auth.uid,
      familyId: familyId,
      instanceId: instanceId,
      scheduleId: scheduleId,
      targetUserId: partnerMatch.userId!,
      isFamilyTask: isFamilyTask,
      reason: reason,
      note: note,
      now: now,
    );

    if (!result.success) {
      return _toolError(result.error ?? 'Failed to send partner help request.');
    }

    return _toolJson(result.toJson());
  }

  Future<Map<String, dynamic>> _toolRespondPartnerHelp(
    Map<String, dynamic> args,
    McpAuthContext auth, {
    DateTime? now,
  }) async {
    final requestId = _optionalString(args, 'requestId') ?? '';
    final action = _optionalString(args, 'action') ?? '';
    if (requestId.isEmpty || action.isEmpty) {
      return _toolError(
          'requestId and action (accept | decline | cancel) are required.');
    }

    final userSnap = await db.collection('users').doc(auth.uid).get();
    final familyId = await _verifiedFamilyId(auth.uid, userSnap.data());
    if (familyId == null) {
      return _toolError('User is not in a family.');
    }

    final result = await partnerHelp.respondHelp(
      callerUid: auth.uid,
      familyId: familyId,
      requestId: requestId,
      action: action,
      now: now,
    );

    if (!result.success) {
      return _toolError(result.error ?? 'Failed to respond to help request.');
    }

    return _toolJson(result.toJson());
  }

  // ---------------------------------------------------------------------------
  // Resources & Prompts
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _handleResourceRead({
    required Map<String, dynamic> params,
    required McpAuthContext auth,
    DateTime? now,
  }) async {
    final uri = _optionalString(params, 'uri') ?? '';
    if (uri.isEmpty) {
      throw ArgumentError('Resource uri is required.');
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    Map<String, dynamic> payload;

    switch (uri) {
      case 'neh://today/plan':
        final plan = await dayPlanApi.getDayPlan(
          callerUid: auth.uid,
          now: effectiveNow,
          maxUpNext: 10,
        );
        payload = plan.toJson();
        break;
      case 'neh://week/overview':
        payload = await dayPlanApi.getWeekOverview(
          callerUid: auth.uid,
          now: effectiveNow,
        );
        break;
      case 'neh://family/help-requests':
        final helpRes = await _toolListHelpRequests(const {}, auth);
        final text = (helpRes['content'] as List).first['text'] as String;
        payload = jsonDecode(text) as Map<String, dynamic>;
        break;
      case 'neh://settings/time-blocks':
        final blockRes =
            await _toolGetTimeBlocks(const {}, auth, now: effectiveNow);
        final text = (blockRes['content'] as List).first['text'] as String;
        payload = jsonDecode(text) as Map<String, dynamic>;
        break;
      default:
        throw ArgumentError('Unknown resource URI: $uri');
    }

    return {
      'contents': [
        {
          'uri': uri,
          'mimeType': 'application/json',
          'text': jsonEncode(payload),
        },
      ],
    };
  }

  Map<String, dynamic> _handlePromptGet(Map<String, dynamic> params) {
    final name = _optionalString(params, 'name') ?? '';
    final rawArgs = params['arguments'];
    final args = rawArgs is Map
        ? Map<String, dynamic>.from(rawArgs)
        : const <String, dynamic>{};

    switch (name) {
      case 'morning_briefing':
        return {
          'description':
              'Summarize today\'s protected blocks, free capacity, and top priorities.',
          'messages': [
            {
              'role': 'user',
              'content': {
                'type': 'text',
                'text':
                    'Call get_day_plan and list_help_requests. Give me a concise morning briefing: my protected Work/School/Fun blocks, open task capacity, top 3 priorities, any pending partner help requests, and whether my day is overbooked. If overbooked, suggest running preview_replan before changing anything.',
              },
            },
          ],
        };
      case 'im_running_behind':
        final delay = args['delayMinutes']?.toString() ?? '30';
        final ctx = args['context']?.toString() ?? '';
        return {
          'description':
              'Confirm-first replan when running behind, protecting Fun time and offering partner handoffs.',
          'messages': [
            {
              'role': 'user',
              'content': {
                'type': 'text',
                'text':
                    'I am running $delay minutes behind${ctx.isNotEmpty ? ' ($ctx)' : ''}. Call preview_replan(delayMinutes: $delay) and get_partner_availability. Present the exact proposed shifts, punts, skips, or Fun-time borrows and wait for my confirmation before calling apply_plan_proposal or ask_partner_for_help.',
              },
            },
          ],
        };
      case 'plan_around_event':
        final title = args['eventTitle']?.toString() ?? 'an appointment';
        final start = args['startTime']?.toString() ?? '';
        final end = args['endTime']?.toString() ?? '';
        return {
          'description':
              'Block out an ad-hoc event today and preview how tasks reflow around it.',
          'messages': [
            {
              'role': 'user',
              'content': {
                'type': 'text',
                'text':
                    'I need to block time for "$title" (${start.isNotEmpty ? '$start–$end' : 'ask me for the time if unclear'}). First call get_time_blocks and get_day_plan, confirm the updated day block override with me before calling set_day_block_override, then run preview_replan so I can approve any task moves.',
              },
            },
          ],
        };
      case 'weekly_capacity_checkin':
        return {
          'description':
              'Review the next 7 days for overloaded days and suggest balanced punts.',
          'messages': [
            {
              'role': 'user',
              'content': {
                'type': 'text',
                'text':
                    'Read neh://week/overview and highlight any days where planned minutes exceed usable open capacity or threaten soft-protected Fun blocks. Suggest concrete ways to rebalance the week.',
              },
            },
          ],
        };
      default:
        throw ArgumentError('Unknown prompt: $name');
    }
  }

  // ---------------------------------------------------------------------------
  // Metadata Schemas
  // ---------------------------------------------------------------------------

  List<Map<String, dynamic>> _toolDefinitions() {
    return [
      {
        'name': 'get_day_plan',
        'description':
            'Computes the user\'s smart day plan (protected blocks, open windows, slotted tasks, capacity, and any overbooking proposal) using the shared DayPlanSolver.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'date': {
              'type': 'string',
              'description':
                  'Optional YYYY-MM-DD civil date (defaults to today).'
            },
            'tzOffsetMinutes': {
              'type': 'integer',
              'description': 'Optional UTC offset in minutes.'
            },
            'nowMinuteOfDay': {
              'type': 'integer',
              'description': 'Optional current minute of day (0..1440).'
            },
          },
        },
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'list_tasks',
        'description':
            'Lists personal and attributable family task instances filtered by optional date and status.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'date': {
              'type': 'string',
              'description': 'Optional YYYY-MM-DD civil date.'
            },
            'status': {
              'type': 'string',
              'enum': ['pending', 'completed', 'skipped', 'all']
            },
            'includeFamily': {'type': 'boolean', 'default': true},
          },
        },
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'get_time_blocks',
        'description':
            'Returns the user\'s recurring protected life blocks (Sleep, Work, School, soft-protected Fun) and any date-specific override.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'date': {
              'type': 'string',
              'description': 'Optional YYYY-MM-DD civil date.'
            },
            'tzOffsetMinutes': {
              'type': 'integer',
              'description': 'Optional UTC offset in minutes (-840..840).'
            },
          },
        },
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'get_partner_availability',
        'description':
            'Computes family partners\' remaining open time windows from their family-readable time-block settings (without accessing private tasks).',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'date': {
              'type': 'string',
              'description': 'Optional YYYY-MM-DD civil date.'
            },
            'tzOffsetMinutes': {'type': 'integer'},
            'nowMinuteOfDay': {'type': 'integer'},
          },
        },
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'list_help_requests',
        'description':
            'Lists pending incoming and/or outgoing partner help handoff requests in the user\'s family.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'direction': {
              'type': 'string',
              'enum': ['incoming', 'outgoing', 'all'],
              'default': 'all'
            },
          },
        },
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'preview_replan',
        'description':
            'Dry-run live replan ("I\'m Running Behind" / low energy) returning exact proposed shifts, punts, skips, Fun borrows, and a short-lived proposalToken. Mutates nothing; always present changes to the user before calling apply_plan_proposal.',
        'inputSchema': {
          'type': 'object',
          'properties': {
            'date': {
              'type': 'string',
              'description': 'Optional YYYY-MM-DD date.'
            },
            'delayMinutes': {'type': 'integer', 'minimum': 0, 'maximum': 1440},
            'busyUntilMinute': {
              'type': 'integer',
              'minimum': 0,
              'maximum': 1440
            },
            'lowEnergy': {
              'type': 'boolean',
              'description': 'If true, clears non-essential flexible tasks.'
            },
            'tzOffsetMinutes': {'type': 'integer'},
            'nowMinuteOfDay': {'type': 'integer'},
          },
        },
        'annotations': {
          'readOnlyHint': true,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'apply_plan_proposal',
        'description':
            'Transactionally commits explicitly user-confirmed changes from a preview_replan proposalToken. Rejects stale or expired proposals.',
        'inputSchema': {
          'type': 'object',
          'required': ['proposalToken'],
          'properties': {
            'proposalToken': {
              'type': 'string',
              'description': 'Token returned by preview_replan.'
            },
            'selectedChangeIds': {
              'type': 'array',
              'items': {'type': 'string'},
              'description':
                  'Optional subset of change IDs to apply (defaults to all actionable previewed changes).',
            },
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': true,
          'idempotentHint': false,
          'openWorldHint': false,
        },
      },
      {
        'name': 'complete_task',
        'description':
            'Marks a personal or family task instance complete transactionally.',
        'inputSchema': {
          'type': 'object',
          'required': ['instanceId'],
          'properties': {
            'instanceId': {'type': 'string'},
            'tzOffsetMinutes': {'type': 'integer'},
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'uncomplete_task',
        'description':
            'Reopens a completed personal or family task instance back to pending.',
        'inputSchema': {
          'type': 'object',
          'required': ['instanceId'],
          'properties': {
            'instanceId': {'type': 'string'},
            'tzOffsetMinutes': {'type': 'integer'},
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': false,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'create_task',
        'description':
            'Creates a one-off personal or family task (schedule + instance) compatible with SchedulerEngine and DayPlanSolver.',
        'inputSchema': {
          'type': 'object',
          'required': ['title'],
          'properties': {
            'title': {'type': 'string'},
            'description': {'type': 'string'},
            'scheduledDate': {
              'type': 'string',
              'description': 'YYYY-MM-DD (defaults to today).'
            },
            'durationMinutes': {
              'type': 'integer',
              'minimum': 1,
              'maximum': 1440
            },
            'priority': {
              'type': 'string',
              'enum': ['low', 'medium', 'high']
            },
            'overbookPolicy': {
              'type': 'string',
              'enum': ['punt', 'skip', 'mustDo']
            },
            'isFamily': {'type': 'boolean', 'default': false},
            'tzOffsetMinutes': {'type': 'integer'},
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': false,
          'idempotentHint': false,
          'openWorldHint': false,
        },
      },
      {
        'name': 'set_day_block_override',
        'description':
            'Sets, merges, or clears date-specific protected time blocks (e.g. ad-hoc appointment, PTO, or sick day) for a given YYYY-MM-DD date. Defaults to mode="merge" to preserve recurring Sleep/Work/Fun blocks; pass mode="replace" to replace all blocks for that date, or blocks=[] to clear overrides.',
        'inputSchema': {
          'type': 'object',
          'required': ['date', 'blocks'],
          'properties': {
            'date': {'type': 'string', 'description': 'YYYY-MM-DD civil date.'},
            'mode': {
              'type': 'string',
              'enum': ['merge', 'replace'],
              'default': 'merge',
              'description':
                  'merge (default) adds/updates blocks alongside existing recurring blocks; replace replaces all blocks for that date.',
            },
            'blocks': {
              'type': 'array',
              'maxItems': 32,
              'items': {
                'type': 'object',
                'required': ['label', 'startMinute', 'endMinute'],
                'properties': {
                  'id': {'type': 'string'},
                  'label': {'type': 'string', 'maxLength': 80},
                  'category': {
                    'type': 'string',
                    'enum': [
                      'sleep',
                      'work',
                      'school',
                      'fun',
                      'commute',
                      'custom'
                    ]
                  },
                  'protection': {
                    'type': 'string',
                    'enum': ['hard', 'soft']
                  },
                  'startMinute': {
                    'type': 'integer',
                    'minimum': 0,
                    'maximum': 1439
                  },
                  'endMinute': {
                    'type': 'integer',
                    'minimum': 1,
                    'maximum': 1440
                  },
                  'enabled': {'type': 'boolean'},
                },
              },
            },
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': true,
          'idempotentHint': true,
          'openWorldHint': false,
        },
      },
      {
        'name': 'ask_partner_for_help',
        'description':
            'Sends an actionable partner help request notification (FCM/Wear OS) asking a family partner to take a task. The task is never reassigned until the partner accepts.',
        'inputSchema': {
          'type': 'object',
          'required': ['instanceId'],
          'properties': {
            'instanceId': {'type': 'string'},
            'targetPartner': {
              'type': 'string',
              'description':
                  'Partner userId, displayName, or email (optional if only one partner exists).'
            },
            'reason': {
              'type': 'string',
              'enum': ['running_behind', 'overbooked', 'low_energy', 'custom']
            },
            'note': {'type': 'string'},
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': false,
          'idempotentHint': false,
          'openWorldHint': false,
        },
      },
      {
        'name': 'respond_partner_help',
        'description':
            'Accepts, declines, or cancels a pending partner help request transactionally.',
        'inputSchema': {
          'type': 'object',
          'required': ['requestId', 'action'],
          'properties': {
            'requestId': {'type': 'string'},
            'action': {
              'type': 'string',
              'enum': ['accept', 'decline', 'cancel']
            },
          },
        },
        'annotations': {
          'readOnlyHint': false,
          'destructiveHint': false,
          'idempotentHint': false,
          'openWorldHint': false,
        },
      },
    ];
  }

  List<Map<String, dynamic>> _resourceDefinitions() {
    return [
      {
        'uri': 'neh://today/plan',
        'name': 'Today\'s Smart Day Plan',
        'description': 'Live computed day plan snapshot and slots for today.',
        'mimeType': 'application/json',
      },
      {
        'uri': 'neh://week/overview',
        'name': '7-Day Capacity Overview',
        'description':
            'Next 7 days of capacity, planned work, and overbooking summaries.',
        'mimeType': 'application/json',
      },
      {
        'uri': 'neh://family/help-requests',
        'name': 'Pending Family Partner Help Requests',
        'description': 'Active incoming and outgoing partner handoff requests.',
        'mimeType': 'application/json',
      },
      {
        'uri': 'neh://settings/time-blocks',
        'name': 'Protected Life Time Blocks',
        'description':
            'Sleep, Work, School, and soft-protected Fun block configuration.',
        'mimeType': 'application/json',
      },
    ];
  }

  List<Map<String, dynamic>> _promptDefinitions() {
    return [
      {
        'name': 'morning_briefing',
        'description':
            'Review today\'s blocks, capacity, top priorities, and partner help requests.',
        'arguments': const <Map<String, dynamic>>[],
      },
      {
        'name': 'im_running_behind',
        'description':
            'Confirm-first replan when running behind, protecting Fun time and checking partner availability.',
        'arguments': [
          {
            'name': 'delayMinutes',
            'description': 'Minutes behind schedule (default 30).',
            'required': false,
          },
          {
            'name': 'context',
            'description': 'Optional context (e.g. stuck in traffic).',
            'required': false,
          },
        ],
      },
      {
        'name': 'plan_around_event',
        'description':
            'Add a one-off time block for an event and preview task reflow.',
        'arguments': [
          {
            'name': 'eventTitle',
            'description': 'Event title',
            'required': true
          },
          {
            'name': 'startTime',
            'description': 'Start time (e.g. 14:00)',
            'required': false
          },
          {
            'name': 'endTime',
            'description': 'End time (e.g. 15:00)',
            'required': false
          },
        ],
      },
      {
        'name': 'weekly_capacity_checkin',
        'description':
            'Audit the next 7 days for overbooking and Fun-block pressure.',
        'arguments': const <Map<String, dynamic>>[],
      },
    ];
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  void _requireScope(McpAuthContext auth, String scope) {
    if (!auth.hasScope(scope)) {
      throw McpScopeDeniedException(
        scope,
        'Insufficient scope: "$scope" is required for this operation.',
      );
    }
  }

  Future<String?> _verifiedFamilyId(
    String uid,
    Map<String, dynamic>? userData,
  ) async {
    final raw = (userData?['familyId'] as String?)?.trim();
    if (raw == null || raw.isEmpty) return null;
    final snap = await db.collection('families').doc(raw).get();
    if (!snap.exists || snap.data() == null) return null;
    final members = snap.data()!['members'];
    if (members is Map && members.containsKey(uid)) return raw;
    return null;
  }

  static ({String? userId, String? error}) _resolvePartnerUserId({
    required Map<String, dynamic> members,
    required String callerUid,
    required String partnerQuery,
  }) {
    final others = members.keys.where((id) => id != callerUid).toList()..sort();
    if (others.isEmpty) {
      return (userId: null, error: 'No other family members found.');
    }

    String describeCandidates(List<String> ids) {
      return ids
          .map((id) => '${_memberName(members[id], fallback: id)} ($id)')
          .join(', ');
    }

    if (partnerQuery.isEmpty) {
      if (others.length == 1) {
        return (userId: others.first, error: null);
      }
      final otherParents = others.where((id) {
        final m = members[id];
        return m is Map && m['role'] == 'parent';
      }).toList();
      if (otherParents.length == 1) {
        return (userId: otherParents.first, error: null);
      }
      return (
        userId: null,
        error:
            'Multiple family members exist; please specify targetPartner: ${describeCandidates(others)}.',
      );
    }

    if (others.contains(partnerQuery)) {
      return (userId: partnerQuery, error: null);
    }

    final lower = partnerQuery.toLowerCase();
    final exactMatches = <String>[];
    final substringMatches = <String>[];
    for (final id in others) {
      final m = members[id];
      if (m is Map) {
        final name = (m['displayName'] as String?)?.trim().toLowerCase() ?? '';
        final email = (m['email'] as String?)?.trim().toLowerCase() ?? '';
        if (name == lower || email == lower) {
          exactMatches.add(id);
        } else if (name.isNotEmpty && name.contains(lower)) {
          substringMatches.add(id);
        }
      }
    }

    if (exactMatches.length == 1) {
      return (userId: exactMatches.first, error: null);
    }
    if (exactMatches.length > 1) {
      return (
        userId: null,
        error:
            'Ambiguous partner "$partnerQuery" matched multiple members: ${describeCandidates(exactMatches)}. Please pass the exact userId.',
      );
    }
    if (substringMatches.length == 1) {
      return (userId: substringMatches.first, error: null);
    }
    if (substringMatches.length > 1) {
      return (
        userId: null,
        error:
            'Ambiguous partner "$partnerQuery" matched multiple members: ${describeCandidates(substringMatches)}. Please specify the full name or userId.',
      );
    }
    return (
      userId: null,
      error:
          'Could not match a family partner for "$partnerQuery". Available members: ${describeCandidates(others)}.',
    );
  }

  static String _memberName(dynamic raw, {required String fallback}) {
    if (raw is Map) {
      final dn = (raw['displayName'] as String?)?.trim();
      if (dn != null && dn.isNotEmpty) return dn;
      final em = (raw['email'] as String?)?.trim();
      if (em != null && em.isNotEmpty) return em;
    }
    return fallback;
  }

  static String? _optionalString(Map<String, dynamic> map, String key) {
    final raw = map[key];
    if (raw == null) return null;
    if (raw is String) return raw.trim();
    throw ArgumentError('$key must be a string.');
  }

  static String _settingsFingerprint(Map<String, dynamic>? settingsData) {
    if (settingsData == null || settingsData.isEmpty) return 'default';
    final canonical = _canonicalJson(_toJsonSafe(settingsData));
    return OAuthService.sha256Hex(jsonEncode(canonical));
  }

  static dynamic _canonicalJson(dynamic value) {
    if (value is Map) {
      final sortedKeys = value.keys.map((k) => k.toString()).toList()..sort();
      return <String, dynamic>{
        for (final k in sortedKeys) k: _canonicalJson(value[k]),
      };
    }
    if (value is List) {
      return value.map(_canonicalJson).toList();
    }
    return value;
  }

  static dynamic _toJsonSafe(dynamic value) {
    if (value == null || value is num || value is String || value is bool) {
      return value;
    }
    if (value is DateTime) return value.toUtc().toIso8601String();
    if (value is Map) {
      return value.map((k, v) => MapEntry(k.toString(), _toJsonSafe(v)));
    }
    if (value is List) {
      return value.map(_toJsonSafe).toList();
    }
    final parsedDate = parseFlexibleDateTime(value);
    if (parsedDate != null) return parsedDate.toUtc().toIso8601String();
    return value.toString();
  }

  static CivilDay? _parseOptionalDay(dynamic raw) {
    if (raw == null) return null;
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      final parsed = CivilDay.tryParse(trimmed);
      if (parsed == null) {
        throw ArgumentError('Invalid date "$trimmed". Expected YYYY-MM-DD.');
      }
      return parsed;
    }
    throw ArgumentError('date must be a YYYY-MM-DD string.');
  }

  static int? _parseOptionalInt(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return raw;
    if (raw is num &&
        raw.isFinite &&
        raw.truncateToDouble() == raw.toDouble()) {
      return raw.toInt();
    }
    if (raw is String && raw.trim().isNotEmpty) {
      final parsed = int.tryParse(raw.trim());
      if (parsed != null) return parsed;
    }
    throw ArgumentError('Expected an integer value, received "$raw".');
  }

  String _randomToken(int byteLength) {
    final bytes = List<int>.generate(byteLength, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static Map<String, dynamic> _toolJson(Map<String, dynamic> data) {
    return {
      'content': [
        {
          'type': 'text',
          'text': jsonEncode(data),
        },
      ],
      'structuredContent': data,
      'isError': false,
    };
  }

  static Map<String, dynamic> _toolError(String message) {
    return {
      'content': [
        {
          'type': 'text',
          'text': message,
        },
      ],
      'isError': true,
    };
  }

  static Map<String, dynamic> _rpcSuccess(
    dynamic id,
    Map<String, dynamic> result,
  ) {
    return {
      'jsonrpc': '2.0',
      'id': id,
      'result': result,
    };
  }

  static Map<String, dynamic> _rpcError(
    dynamic id,
    int code,
    String message,
  ) {
    return {
      'jsonrpc': '2.0',
      'id': id,
      'error': {
        'code': code,
        'message': message,
      },
    };
  }
}
