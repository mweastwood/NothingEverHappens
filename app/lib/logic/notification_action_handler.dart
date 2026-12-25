import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../firebase_options_dev.dart' as dev;
import '../firebase_options_prod.dart' as prod;
import '../l10n/app_localizations.dart';
import '../l10n/app_localizations_en.dart';
import '../main.dart' show AppConfig, AppEnvironment;
import 'app_clock.dart';
import 'civil_day.dart';
import 'day_plan_solver.dart';
import 'hive_isolate_coordinator.dart';
import 'hive_local_data_source.dart';
import 'notification_action_bridge.dart';
import 'notification_service.dart';
import 'partner_help_client.dart';
import 'task_instance.dart';
import 'task_repository.dart';
import 'task_schedule.dart';
import 'task_sync_service.dart';
import 'unified_task_repository.dart';

/// Stable action identifiers attached to Android (and bridged Wear OS) task
/// reminder and partner-help notifications.
abstract final class NotificationActionIds {
  static const String done = 'action_done';
  static const String snooze15m = 'action_snooze_15m';
  static const String runningBehind = 'action_running_behind';
  static const String helpAccept = 'action_help_accept';
  static const String helpDecline = 'action_help_decline';
}

/// Request payload emitted when the user taps the "Running Behind" notification
/// action (on phone or Wear OS watch) so the UI opens [RunningBehindSheet].
class RunningBehindTrigger {
  final int initialDelayMinutes;
  final String? sourceTaskTitle;
  final DateTime triggeredAt;

  const RunningBehindTrigger({
    this.initialDelayMinutes = 30,
    this.sourceTaskTitle,
    required this.triggeredAt,
  });
}

/// Holds a pending request from a notification tap to open the
/// "I'm Running Behind" live replan sheet once [HomeScreen] is mounted.
class PendingRunningBehindPromptNotifier
    extends Notifier<RunningBehindTrigger?> {
  @override
  RunningBehindTrigger? build() => null;

  void trigger(RunningBehindTrigger request) {
    state = request;
  }

  void clear() {
    state = null;
  }
}

final pendingRunningBehindPromptProvider =
    NotifierProvider<PendingRunningBehindPromptNotifier, RunningBehindTrigger?>(
      PendingRunningBehindPromptNotifier.new,
    );

/// Structured JSON payload attached to scheduled task notifications so action
/// buttons ("Done", "Snooze 15m", "Running Behind") know which task/instance
/// triggered the alarm.
class NotificationActionPayload {
  final String scheduleId;
  final String? instanceId;
  final String title;
  final CivilDay? scheduledDate;

  const NotificationActionPayload({
    required this.scheduleId,
    this.instanceId,
    required this.title,
    this.scheduledDate,
  });

  String toJsonString() {
    final map = <String, dynamic>{
      'scheduleId': scheduleId,
      if (instanceId != null && instanceId!.isNotEmpty)
        'instanceId': instanceId,
      'title': title,
      if (scheduledDate != null)
        'scheduledDate': scheduledDate!.toIso8601String(),
    };
    return jsonEncode(map);
  }

  static NotificationActionPayload? tryParse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final scheduleId = decoded['scheduleId'] as String?;
      if (scheduleId == null || scheduleId.isEmpty) return null;
      final instanceId = decoded['instanceId'] as String?;
      final title = (decoded['title'] as String?) ?? '';
      final rawDate = decoded['scheduledDate'] as String?;
      CivilDay? scheduledDate;
      if (rawDate != null && rawDate.isNotEmpty) {
        try {
          scheduledDate = CivilDay.parse(rawDate);
        } catch (_) {}
      }
      return NotificationActionPayload(
        scheduleId: scheduleId,
        instanceId: (instanceId != null && instanceId.isNotEmpty)
            ? instanceId
            : null,
        title: title,
        scheduledDate: scheduledDate,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Structured JSON payload attached to partner-help push notifications so
/// "Accept" and "Can't today" actions (on phone or Wear OS) can call
/// `respondPartnerHelp` directly.
class PartnerHelpNotificationPayload {
  final String requestId;
  final String familyId;
  final String? taskTitle;
  final String? requestedByName;
  final String? note;

  const PartnerHelpNotificationPayload({
    required this.requestId,
    required this.familyId,
    this.taskTitle,
    this.requestedByName,
    this.note,
  });

  String toJsonString() {
    return jsonEncode(<String, dynamic>{
      'type': 'partner_help_request',
      'requestId': requestId,
      'familyId': familyId,
      if (taskTitle != null && taskTitle!.isNotEmpty) 'taskTitle': taskTitle,
      if (requestedByName != null && requestedByName!.isNotEmpty)
        'requestedByName': requestedByName,
      if (note != null && note!.isNotEmpty) 'note': note,
    });
  }

  static PartnerHelpNotificationPayload? tryParse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final requestId = (decoded['requestId'] as String?)?.trim() ?? '';
      final familyId = (decoded['familyId'] as String?)?.trim() ?? '';
      if (requestId.isEmpty || familyId.isEmpty) return null;
      final taskTitle = (decoded['taskTitle'] as String?)?.trim();
      final requestedByName = (decoded['requestedByName'] as String?)?.trim();
      final note = (decoded['note'] as String?)?.trim();
      return PartnerHelpNotificationPayload(
        requestId: requestId,
        familyId: familyId,
        taskTitle: (taskTitle != null && taskTitle.isNotEmpty)
            ? taskTitle
            : null,
        requestedByName: (requestedByName != null && requestedByName.isNotEmpty)
            ? requestedByName
            : null,
        note: (note != null && note.isNotEmpty) ? note : null,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Pure, testable processor for actionable notification taps (foreground,
/// forwarded background, or cold-background).
abstract final class NotificationActionProcessor {
  static const Duration defaultSnoozeDuration = Duration(minutes: 15);

  /// Handles a notification action identified by [actionId] and [payloadJson].
  ///
  /// When [scheduleLookup] is provided, schedule metadata is read directly
  /// without calling `repository.getTasks()` (avoiding unawaited background
  /// missed-policy scheduling in short-lived isolates).
  ///
  /// Returns `true` if the action was recognized and processed, or `false` if
  /// ignored / not applicable.
  static Future<bool> handleAction({
    required String? actionId,
    required String? payloadJson,
    TaskRepository? repository,
    NotificationService? notificationService,
    PartnerHelpClient? partnerHelpClient,
    TaskSchedule? Function(String scheduleId)? scheduleLookup,
    String? userId,
    DateTime? now,
    void Function(RunningBehindTrigger trigger)? onOpenRunningBehind,
  }) async {
    if (actionId == null || actionId.isEmpty) return false;
    final effectiveNow = now ?? AppClock.now;

    if (actionId == NotificationActionIds.helpAccept ||
        actionId == NotificationActionIds.helpDecline) {
      final helpPayload = PartnerHelpNotificationPayload.tryParse(payloadJson);
      if (helpPayload == null || partnerHelpClient == null) return false;
      final response = await partnerHelpClient.respondPartnerHelp(
        familyId: helpPayload.familyId,
        requestId: helpPayload.requestId,
        action: actionId == NotificationActionIds.helpAccept
            ? 'accept'
            : 'decline',
      );
      if (!response.success && notificationService != null) {
        await showPartnerHelpFailureNotification(
          notificationService: notificationService,
          requestId: helpPayload.requestId,
        );
      }
      return response.success;
    }

    final payload = NotificationActionPayload.tryParse(payloadJson);

    switch (actionId) {
      case NotificationActionIds.runningBehind:
        onOpenRunningBehind?.call(
          RunningBehindTrigger(
            initialDelayMinutes: 30,
            sourceTaskTitle: (payload != null && payload.title.isNotEmpty)
                ? payload.title
                : null,
            triggeredAt: effectiveNow,
          ),
        );
        return true;

      case NotificationActionIds.done:
        if (payload == null || repository == null) return false;
        final target = await _resolvePendingInstance(repository, payload);
        if (target == null) return false;
        await repository.completeTaskInstance(target.id);
        // Family task completions skip local notification rescheduling in
        // UnifiedTaskRepository; explicitly cancel or resync so any prior
        // snoozed alarm for this task does not fire after completion.
        if (target.isFamily && notificationService != null) {
          final remaining = await repository.getInstances().first;
          final hasOtherPending = remaining.any(
            (i) =>
                i.scheduleId == target.scheduleId &&
                i.id != target.id &&
                i.status == TaskStatus.pending,
          );
          final schedule = await _resolveSchedule(
            repository,
            target.scheduleId,
            scheduleLookup: scheduleLookup,
          );
          if (hasOtherPending && schedule != null) {
            await notificationService.scheduleNotifications(schedule);
          } else {
            await notificationService.cancelNotifications(target.scheduleId);
          }
        }
        return true;

      case NotificationActionIds.snooze15m:
        if (payload == null) return false;
        final snoozeUntil = effectiveNow.add(defaultSnoozeDuration);
        TaskInstance? target;
        TaskSchedule? schedule;
        if (repository != null) {
          target = await _resolvePendingInstance(repository, payload);
          schedule = await _resolveSchedule(
            repository,
            payload.scheduleId,
            scheduleLookup: scheduleLookup,
          );
          if (target != null &&
              target.scheduledDate == CivilDay.fromDateTime(snoozeUntil)) {
            final newStart = (snoozeUntil.hour * 60 + snoozeUntil.minute).clamp(
              0,
              1439,
            );
            final durationMinutes = _resolveDurationMinutes(target, schedule);
            final newEnd = (newStart + durationMinutes).clamp(
              newStart + 1,
              1440,
            );
            await repository.saveTaskInstance(
              target.copyWith(
                plannedStartMinute: newStart,
                plannedEndMinute: newEnd,
                statusReason: InstanceStatusReason.userModified.value,
                lastModifiedByUserId: userId,
                updatedAt: effectiveNow.toUtc(),
              ),
            );
          }
        }
        await notificationService?.snoozeTaskNotification(
          scheduleId: payload.scheduleId,
          instanceId: target?.id ?? payload.instanceId,
          title: payload.title.isNotEmpty
              ? payload.title
              : (target?.title ?? schedule?.title ?? 'Task reminder'),
          body: (schedule != null && schedule.description.isNotEmpty)
              ? schedule.description
              : target?.description,
          scheduledDate:
              target?.scheduledDate ??
              payload.scheduledDate ??
              CivilDay.fromDateTime(snoozeUntil),
          delay: defaultSnoozeDuration,
        );
        return true;

      default:
        return false;
    }
  }

  static Future<TaskInstance?> _resolvePendingInstance(
    TaskRepository repository,
    NotificationActionPayload payload,
  ) async {
    final instances = await repository.getInstances().first;
    if (payload.instanceId != null) {
      for (final inst in instances) {
        if (inst.id == payload.instanceId &&
            inst.status == TaskStatus.pending) {
          return inst;
        }
      }
    }
    final matching =
        instances
            .where(
              (i) =>
                  i.scheduleId == payload.scheduleId &&
                  i.status == TaskStatus.pending,
            )
            .toList()
          ..sort((a, b) => a.scheduledDate.compareTo(b.scheduledDate));
    if (matching.isEmpty) return null;
    if (payload.scheduledDate != null) {
      for (final inst in matching) {
        if (inst.scheduledDate == payload.scheduledDate) return inst;
      }
    }
    return matching.first;
  }

  static Future<TaskSchedule?> _resolveSchedule(
    TaskRepository repository,
    String scheduleId, {
    TaskSchedule? Function(String scheduleId)? scheduleLookup,
  }) async {
    if (scheduleLookup != null) {
      return scheduleLookup(scheduleId);
    }
    try {
      final schedules = await repository.getTasks().first;
      for (final s in schedules) {
        if (s.id == scheduleId) return s;
      }
    } catch (_) {}
    return null;
  }

  static int _resolveDurationMinutes(
    TaskInstance inst,
    TaskSchedule? schedule,
  ) {
    if (inst.plannedStartMinute != null &&
        inst.plannedEndMinute != null &&
        inst.plannedEndMinute! > inst.plannedStartMinute!) {
      return (inst.plannedEndMinute! - inst.plannedStartMinute!).clamp(1, 1440);
    }
    return DayPlanSolver.effectiveDurationMinutes(inst, schedule);
  }
}

/// Top-level background entry point invoked by `flutter_local_notifications`
/// when a user taps a silent notification action (`showsUserInterface: false`,
/// e.g. "Done" or "Snooze 15m") from Android or a bridged Wear OS watch.
///
/// Coordinates strictly with [NotificationActionBridge] and
/// [HiveIsolateCoordinator] so Hive box file descriptors are never opened
/// concurrently with an active foreground UI isolate.
@pragma('vm:entry-point')
Future<void> onDidReceiveBackgroundNotificationResponse(
  NotificationResponse response,
) async {
  WidgetsFlutterBinding.ensureInitialized();

  final actionId = response.actionId;
  if (actionId == null || actionId.isEmpty) return;

  // 1. If a live foreground UI isolate is running in this OS process, forward
  // the action over IsolateNameServer so the foreground isolate executes it
  // with its live TaskRepository + NotificationService (zero Hive contention!).
  final forwarded = await NotificationActionBridge.tryForwardToForeground(
    actionId: actionId,
    payload: response.payload,
    input: response.input,
  );
  if (forwarded) return;

  final isPartnerHelpAction =
      actionId == NotificationActionIds.helpAccept ||
      actionId == NotificationActionIds.helpDecline;

  if (isPartnerHelpAction) {
    await _handleBackgroundPartnerHelpAction(
      actionId: actionId,
      payloadJson: response.payload,
    );
    return;
  }

  // 2. Never open Hive in a background isolate if a foreground UI isolate is
  // currently active (even if its notification bridge is not registered yet).
  if (await HiveIsolateCoordinator.isForegroundIsolateActive()) {
    return;
  }

  // 3. Cold-background execution: acquire the exclusive background Hive lock.
  var foregroundRequested = false;
  final cancelCompleter = Completer<void>();
  final acquired = await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
    onForegroundRequested: () {
      foregroundRequested = true;
      if (!cancelCompleter.isCompleted) {
        cancelCompleter.complete();
      }
    },
  );
  if (!acquired) return;

  if (foregroundRequested ||
      await HiveIsolateCoordinator.isForegroundIsolateActive()) {
    HiveIsolateCoordinator.clearBackgroundWorkerBusy();
    return;
  }

  final hiveDataSource = HiveLocalDataSource();
  try {
    if (foregroundRequested) return;
    await hiveDataSource.init();
    if (foregroundRequested) return;

    final envName = hiveDataSource.getAppEnvironment();
    final isProd = envName == AppEnvironment.prod.name;
    AppConfig.environment = isProd ? AppEnvironment.prod : AppEnvironment.dev;

    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: isProd
            ? prod.DefaultFirebaseOptions.currentPlatform
            : dev.DefaultFirebaseOptions.currentPlatform,
      );
    }
    if (foregroundRequested) return;

    final currentUser = fb_auth.FirebaseAuth.instance.currentUser;
    if (currentUser != null && !foregroundRequested) {
      final isActivePremium = hiveDataSource.getIsActivePremium() ?? false;
      final syncService = TaskSyncService(
        firestore: FirebaseFirestore.instance,
        localDataSource: hiveDataSource,
        userId: currentUser.uid,
        isActivePremium: isActivePremium,
      );
      TaskSchedule? lookupSchedule(String taskId) =>
          hiveDataSource.getTasks().where((t) => t.id == taskId).firstOrNull;
      final notificationService = PlatformNotificationService(
        taskLookup: lookupSchedule,
        instancesLookup: (taskId) => hiveDataSource
            .getInstances()
            .where((i) => i.scheduleId == taskId)
            .toList(),
        registerBackgroundCallback: false,
        requestPermissions: false,
      );
      final repo = UnifiedTaskRepository(
        localDataSource: hiveDataSource,
        syncService: syncService,
        userId: currentUser.uid,
        firestore: FirebaseFirestore.instance,
        notificationService: notificationService,
      );
      try {
        if (!foregroundRequested) {
          await NotificationActionProcessor.handleAction(
            actionId: actionId,
            payloadJson: response.payload,
            repository: repo,
            notificationService: notificationService,
            scheduleLookup: lookupSchedule,
            userId: currentUser.uid,
          );
        }
        if (!foregroundRequested) {
          final syncFuture =
              () async {
                await syncService.sync();
                if (syncService.isSyncing) {
                  await syncService.isSyncingStream.firstWhere(
                    (syncing) => !syncing,
                  );
                }
              }().catchError((Object e) {
                debugPrint('Background notification action sync error: $e');
              });
          await Future.any<void>([syncFuture, cancelCompleter.future]);
        }
      } finally {
        repo.dispose();
        syncService.dispose();
        await notificationService.dispose();
      }
    }
  } catch (e) {
    debugPrint('Background notification action handler error: $e');
  } finally {
    await hiveDataSource.dispose(closeBoxes: true);
    HiveIsolateCoordinator.clearBackgroundWorkerBusy();
  }
}

/// Posts a localized status notification instructing the user to open the app
/// when a silent partner-help action ("Accept" / "Can't today") fails.
Future<void> showPartnerHelpFailureNotification({
  required NotificationService notificationService,
  String? requestId,
}) async {
  AppLocalizations l10n;
  try {
    l10n = lookupAppLocalizations(PlatformDispatcher.instance.locale);
  } catch (_) {
    l10n = AppLocalizationsEn();
  }
  await notificationService.showPartnerHelpStatusNotification(
    requestId: (requestId != null && requestId.isNotEmpty)
        ? '${requestId}_err'
        : 'partner_help_err_${AppClock.now.millisecondsSinceEpoch}',
    title: l10n.partnerHelpActionFailedTitle,
    body: l10n.partnerHelpActionFailedBody,
  );
}

Future<void> _handleBackgroundPartnerHelpAction({
  required String actionId,
  required String? payloadJson,
}) async {
  final parsedPayload = PartnerHelpNotificationPayload.tryParse(payloadJson);
  var handled = false;
  try {
    if (Firebase.apps.isEmpty) {
      // Try native flavor config first (google-services.json / GoogleService-Info.plist)
      // so partner-help responses work without ever touching Hive or blocking on
      // foreground startup.
      try {
        await Firebase.initializeApp();
      } catch (_) {
        // Fallback: briefly read saved AppEnvironment from Hive only when no
        // foreground isolate holds Hive open.
        if (!await HiveIsolateCoordinator.isForegroundIsolateActive()) {
          final acquired =
              await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy();
          if (acquired) {
            final hiveDataSource = HiveLocalDataSource();
            var isProd = false;
            try {
              await hiveDataSource.init();
              isProd =
                  hiveDataSource.getAppEnvironment() ==
                  AppEnvironment.prod.name;
            } finally {
              await hiveDataSource.dispose(closeBoxes: true);
              HiveIsolateCoordinator.clearBackgroundWorkerBusy();
            }
            AppConfig.environment = isProd
                ? AppEnvironment.prod
                : AppEnvironment.dev;
            if (Firebase.apps.isEmpty) {
              await Firebase.initializeApp(
                options: isProd
                    ? prod.DefaultFirebaseOptions.currentPlatform
                    : dev.DefaultFirebaseOptions.currentPlatform,
              );
            }
          }
        }
      }
    }

    if (Firebase.apps.isNotEmpty) {
      final currentUser = fb_auth.FirebaseAuth.instance.currentUser;
      if (currentUser != null) {
        final helpClient = PartnerHelpClient(
          auth: fb_auth.FirebaseAuth.instance,
        );
        try {
          handled = await NotificationActionProcessor.handleAction(
            actionId: actionId,
            payloadJson: payloadJson,
            partnerHelpClient: helpClient,
            userId: currentUser.uid,
          );
        } finally {
          helpClient.dispose();
        }
      }
    }
  } catch (e) {
    debugPrint('Background partner help action error: $e');
  }

  if (!handled) {
    final fallbackNotif = PlatformNotificationService(
      registerBackgroundCallback: false,
      requestPermissions: false,
      useHiveTracking: false,
    );
    try {
      await showPartnerHelpFailureNotification(
        notificationService: fallbackNotif,
        requestId: parsedPayload?.requestId,
      );
    } catch (e) {
      debugPrint('Failed to show partner help fallback notification: $e');
    } finally {
      await fallbackNotif.dispose();
    }
  }
}
