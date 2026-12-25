import 'dart:convert';
import 'dart:js' as js;

import 'package:functions/src/handlers/account_deletion.dart';
import 'package:functions/src/handlers/auth_helpers.dart';
import 'package:functions/src/handlers/cleanup_history.dart';
import 'package:functions/src/handlers/day_plan_api.dart';
import 'package:functions/src/handlers/family_scheduler.dart';
import 'package:functions/src/handlers/mcp_handler.dart';
import 'package:functions/src/handlers/oauth_handlers.dart';
import 'package:functions/src/handlers/partner_help.dart';
import 'package:functions/src/handlers/status.dart';
import 'package:functions/src/handlers/task_events.dart';
import 'package:functions/src/interop/firebase_admin.dart';
import 'package:functions/src/interop/firebase_functions.dart';
import 'package:functions/src/interop/node_interop.dart';
import 'package:functions/src/services/family_scheduler_service.dart';

void main() {
  initializeFirebaseAdmin();

  // 1. deleteUserAccount endpoint
  final deleteUserAccountFn = onRequest({'cors': true, 'memory': '256MiB'}, (
    req,
    res,
  ) async {
    await handleDeleteUserAccount(req, res);
  });
  exportFunction('deleteUserAccount', deleteUserAccountFn);

  // 2. reportExternalTaskEvent endpoint
  final reportExternalTaskEventFn = onRequest(
    {'cors': true, 'memory': '256MiB'},
    (req, res) async {
      await handleReportExternalTaskEvent(req, res);
    },
  );
  exportFunction('reportExternalTaskEvent', reportExternalTaskEventFn);

  // 3. cleanupExpiredHistory scheduled function
  final cleanupExpiredHistoryFn = onSchedule(
    {
      'schedule': '0 3 * * *',
      'timeZone': 'UTC',
      'memory': '256MiB',
      'timeoutSeconds': 120,
    },
    (event) async {
      logInfo('Starting scheduled task history cleanup...');
      try {
        final db = getFirebaseAdminDb();
        final result = await processHistoryCleanup(db);
        logInfo(
          'Scheduled task history cleanup finished successfully. Total deleted: ${result.totalDeleted}, Batches: ${result.batchesProcessed}, Duration: ${result.durationMs}ms',
        );
      } catch (error, stackTrace) {
        logError(
          'Scheduled task history cleanup failed: $error\n$stackTrace',
          error,
        );
        rethrow;
      }
    },
  );
  exportFunction('cleanupExpiredHistory', cleanupExpiredHistoryFn);

  // 4. status endpoint
  final statusFn = onRequest({'cors': true, 'memory': '128MiB'}, (
    req,
    res,
  ) async {
    await handleStatus(req, res);
  });
  exportFunction('status', statusFn);

  // 5. scheduleFamilyTasks scheduled function (hourly)
  final scheduleFamilyTasksFn = onSchedule(
    {
      'schedule': '0 * * * *',
      'timeZone': 'UTC',
      'memory': '256MiB',
      'timeoutSeconds': 300,
    },
    (event) async {
      logInfo('Starting scheduled family tasks evaluation...');
      try {
        final db = getFirebaseAdminDb();
        final service = FamilySchedulerService(db);
        final result = await service.processAllFamilies();
        logInfo(
          'Scheduled family tasks evaluation finished successfully. Families: ${result.familiesProcessed}, Spawned: ${result.totalInstancesSpawned}, Updated: ${result.totalInstancesUpdated}, Deleted: ${result.totalInstancesDeleted}, Schedules: ${result.totalSchedulesUpdated}, Duration: ${result.durationMs}ms',
        );
      } catch (error, stackTrace) {
        logError(
          'Scheduled family tasks evaluation failed: $error\n$stackTrace',
          error,
        );
        rethrow;
      }
    },
  );
  exportFunction('scheduleFamilyTasks', scheduleFamilyTasksFn);

  // 6. processFamilySchedule HTTP endpoint
  final processFamilyScheduleFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 120},
    (req, res) async {
      await handleProcessFamilySchedule(req, res);
    },
  );
  exportFunction('processFamilySchedule', processFamilyScheduleFn);

  // 6b. requestPartnerHelp HTTP endpoint
  final requestPartnerHelpFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleRequestPartnerHelp(req, res);
    },
  );
  exportFunction('requestPartnerHelp', requestPartnerHelpFn);

  // 6c. respondPartnerHelp HTTP endpoint
  final respondPartnerHelpFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleRespondPartnerHelp(req, res);
    },
  );
  exportFunction('respondPartnerHelp', respondPartnerHelpFn);

  // 6d. dayPlan HTTP endpoint (Wear OS Tile + MCP server foundation)
  final dayPlanFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleGetDayPlan(req, res);
    },
  );
  exportFunction('dayPlan', dayPlanFn);

  // 6e. completeTask HTTP endpoint (Wear OS Tile + MCP server foundation)
  final completeTaskFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleCompleteTask(req, res);
    },
  );
  exportFunction('completeTask', completeTaskFn);

  // 6f. replanDay HTTP endpoint (confirm-first mid-day replanning)
  final replanDayFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleReplanDay(req, res);
    },
  );
  exportFunction('replanDay', replanDayFn);

  // 6g. oauthServer HTTP endpoint (OAuth 2.1 + PKCE + DCR + Discovery + PAT)
  final oauthServerFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleOAuthServer(req, res);
    },
  );
  exportFunction('oauthServer', oauthServerFn);

  // 6h. mcpServer HTTP endpoint (Stateless Streamable HTTP MCP JSON-RPC 2.0)
  final mcpServerFn = onRequest(
    {'cors': true, 'memory': '256MiB', 'timeoutSeconds': 60},
    (req, res) async {
      await handleMcpServer(req, res);
    },
  );
  exportFunction('mcpServer', mcpServerFn);

  // 7. export processHistoryCleanup for testing & direct invocation parity
  exportFunction(
    'processHistoryCleanup',
    js.allowInterop(([
      dynamic jsDb,
      dynamic now,
      int? batchLimit,
      int? maxBatches,
    ]) {
      final db = getFirebaseAdminDb(jsDb);
      return futureToJsPromise(
        processHistoryCleanup(
          db,
          now,
          batchLimit ?? 500,
          maxBatches ?? 20,
        ).then((res) => res.toJson()),
      );
    }),
  );

  // 8. export processFamilyScheduleDirect for testing & direct invocation parity
  exportFunction(
    'processFamilyScheduleDirect',
    js.allowInterop(([
      dynamic jsDb,
      String? familyId,
      dynamic now,
      dynamic timeZoneOffsetMinutes,
    ]) {
      final db = getFirebaseAdminDb(jsDb);
      return futureToJsPromise(
        processFamilyScheduleDirect(
          db,
          familyId: familyId,
          now: now,
          timeZoneOffsetMinutes: timeZoneOffsetMinutes,
        ).then((res) {
          return res is FamilyScheduleSummary
              ? res.toJson()
              : (res as FamilySchedulerResult).toJson();
        }),
      );
    }),
  );

  // 9. export processExternalTaskEventDirect for testing & direct invocation parity
  exportFunction(
    'processExternalTaskEventDirect',
    js.allowInterop(([dynamic jsDb, dynamic rawEvent, dynamic now]) {
      return futureToJsPromise(
        (() async {
          final db = getFirebaseAdminDb(jsDb);
          Map<String, dynamic> eventMap;
          if (rawEvent is String) {
            eventMap = jsonDecode(rawEvent) as Map<String, dynamic>;
          } else if (rawEvent is Map) {
            eventMap = Map<String, dynamic>.from(rawEvent);
          } else if (rawEvent != null) {
            final jsonStr = js.context['JSON'].callMethod('stringify', [
              rawEvent,
            ]) as String?;
            eventMap = jsonStr != null
                ? jsonDecode(jsonStr) as Map<String, dynamic>
                : <String, dynamic>{};
          } else {
            eventMap = <String, dynamic>{};
          }
          final validation = validateTaskEvent(eventMap);
          if (!validation.valid || validation.event == null) {
            throw ArgumentError(validation.error ?? 'Invalid task event');
          }
          final nowDate = parseFlexibleTimestamp(now);
          final result = await processExternalTaskEvent(
            db,
            validation.event!,
            now: nowDate,
          );
          return result.toJson();
        })(),
      );
    }),
  );

  // 10. export queryWhereDirect for testing & query conversion verification parity
  exportFunction(
    'queryWhereDirect',
    js.allowInterop(([dynamic jsDb, dynamic whereArgs]) {
      return futureToJsPromise(
        (() async {
          final db = getFirebaseAdminDb(jsDb);
          Query query = db.collection('test_col');
          List<dynamic> clauses = [];
          final jsonStr = whereArgs is String
              ? whereArgs
              : js.context['JSON'].callMethod('stringify', [whereArgs])
                  as String?;
          if (jsonStr != null) {
            final decoded = jsonDecode(jsonStr);
            if (decoded is List) {
              clauses = decoded;
            }
          }
          for (final clause in clauses) {
            if (clause is Map) {
              final field = clause['field']?.toString() ?? 'field';
              final op = clause['op']?.toString() ?? '==';
              dynamic val = clause['value'];
              if (clause['isDateTime'] == true && val != null) {
                val = parseFlexibleTimestamp(val);
              } else if (clause['isNonStringKeys'] == true) {
                val = {1: 'first', 2: 'second'};
              }
              query = query.where(field, op, val);
            }
          }
          return true;
        })(),
      );
    }),
  );

  // 11. export getFirebaseAdminDb for testing & default modular DB initialization parity
  exportFunction(
    'getFirebaseAdminDb',
    js.allowInterop(([dynamic jsDb]) {
      final db = getFirebaseAdminDb(jsDb);
      return db.rawDb;
    }),
  );

  // 12. export sendMulticastDirect for testing JsMessagingService marshaling & stale-token pruning
  exportFunction(
    'sendMulticastDirect',
    js.allowInterop(([
      dynamic jsMessaging,
      dynamic tokensArg,
      String? title,
      String? body,
      dynamic dataArg,
      String? androidChannelId,
      String? apnsCategory,
    ]) {
      return futureToJsPromise(
        (() async {
          final messaging = getFirebaseAdminMessaging(jsMessaging);
          final tokensJson = js.context['JSON'].callMethod('stringify', [
            tokensArg,
          ]) as String?;
          final tokens = tokensJson != null
              ? (jsonDecode(tokensJson) as List)
                  .map((e) => e.toString())
                  .toList()
              : <String>[];
          final dataMap = <String, String>{};
          if (dataArg != null) {
            final dataJson = js.context['JSON'].callMethod('stringify', [
              dataArg,
            ]) as String?;
            if (dataJson != null) {
              final decoded = jsonDecode(dataJson);
              if (decoded is Map) {
                for (final entry in decoded.entries) {
                  dataMap[entry.key.toString()] = entry.value.toString();
                }
              }
            }
          }
          final res = await messaging.sendEachForMulticast(
            tokens: tokens,
            title: title ?? '',
            body: body ?? '',
            data: dataMap,
            androidChannelId: androidChannelId,
            apnsCategory: apnsCategory,
          );
          return {
            'successCount': res.successCount,
            'failureCount': res.failureCount,
            'invalidTokens': res.invalidTokens,
          };
        })(),
      );
    }),
  );

  // 13. export runTransactionDirect for testing JsFirestoreDatabase.runTransaction parity
  exportFunction(
    'runTransactionDirect',
    js.allowInterop(([dynamic jsDb, String? docId]) {
      return futureToJsPromise(
        (() async {
          final db = getFirebaseAdminDb(jsDb);
          final ref = db.collection('tx_test').doc(docId ?? 'doc-1');
          final updatedCount = await db.runTransaction<int>((tx) async {
            final snap = await tx.get(ref);
            final current = (snap.data()?['count'] as num?)?.toInt() ?? 0;
            final next = current + 1;
            tx.set(ref, {'count': next});
            return next;
          });
          return {'count': updatedCount};
        })(),
      );
    }),
  );

  // 14. export invokeDayPlanHttpDirect for JS bundle interop testing of
  // JsHttpRequest.query and JsHttpResponse.json on dayPlan, completeTask, replanDay
  exportFunction(
    'invokeDayPlanHttpDirect',
    js.allowInterop(([
      String? endpoint,
      dynamic jsDb,
      dynamic jsAuth,
      dynamic rawReq,
      dynamic rawRes,
      dynamic now,
    ]) {
      return futureToJsPromise(
        (() async {
          final db = getFirebaseAdminDb(jsDb);
          final auth = getFirebaseAdminAuth(jsAuth);
          final httpReq = wrapRawHttpRequest(rawReq);
          final httpRes = wrapRawHttpResponse(rawRes);
          final nowDate = parseFlexibleTimestamp(now);

          switch (endpoint) {
            case 'dayPlan':
              await handleGetDayPlan(
                httpReq,
                httpRes,
                db: db,
                auth: auth,
                now: nowDate,
              );
              break;
            case 'completeTask':
              await handleCompleteTask(
                httpReq,
                httpRes,
                db: db,
                auth: auth,
                now: nowDate,
              );
              break;
            case 'replanDay':
              await handleReplanDay(
                httpReq,
                httpRes,
                db: db,
                auth: auth,
                now: nowDate,
              );
              break;
            default:
              throw ArgumentError('Unknown day plan endpoint: $endpoint');
          }
          return true;
        })(),
      );
    }),
  );

  // 15. export invokeOAuthHttpDirect & invokeMcpHttpDirect for full OAuth 2.1
  // PKCE + Streamable HTTP MCP round-trip verification in the compiled JS bundle
  exportFunction(
    'invokeOAuthHttpDirect',
    js.allowInterop(([
      dynamic jsDb,
      dynamic jsAuth,
      dynamic rawReq,
      dynamic rawRes,
      String? originOverride,
      dynamic now,
    ]) {
      return futureToJsPromise(
        (() async {
          final db = getFirebaseAdminDb(jsDb);
          final auth = jsAuth != null ? getFirebaseAdminAuth(jsAuth) : null;
          final httpReq = wrapRawHttpRequest(rawReq);
          final httpRes = wrapRawHttpResponse(rawRes);
          final nowDate = parseFlexibleTimestamp(now);
          await handleOAuthServer(
            httpReq,
            httpRes,
            db: db,
            auth: auth,
            originOverride: originOverride,
            now: nowDate,
          );
          return true;
        })(),
      );
    }),
  );

  exportFunction(
    'invokeMcpHttpDirect',
    js.allowInterop(([
      dynamic jsDb,
      dynamic jsAuth,
      dynamic jsMessaging,
      dynamic rawReq,
      dynamic rawRes,
      String? originOverride,
      dynamic now,
    ]) {
      return futureToJsPromise(
        (() async {
          final db = getFirebaseAdminDb(jsDb);
          final auth = jsAuth != null ? getFirebaseAdminAuth(jsAuth) : null;
          final messaging = jsMessaging != null
              ? getFirebaseAdminMessaging(jsMessaging)
              : null;
          final httpReq = wrapRawHttpRequest(rawReq);
          final httpRes = wrapRawHttpResponse(rawRes);
          final nowDate = parseFlexibleTimestamp(now);
          await handleMcpServer(
            httpReq,
            httpRes,
            db: db,
            auth: auth,
            messaging: messaging,
            originOverride: originOverride,
            now: nowDate,
          );
          return true;
        })(),
      );
    }),
  );
}
