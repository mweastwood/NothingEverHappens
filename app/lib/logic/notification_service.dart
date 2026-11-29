import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:timezone/timezone.dart' as tz;
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:hive/hive.dart';

import 'task_schedule.dart';
import 'task_instance.dart';
import 'civil_day.dart';
import 'relative_time.dart';
import 'app_clock.dart';
import 'scheduler_engine.dart';
import 'hive_local_data_source.dart';
import 'notification_helper.dart';

final notificationServiceProvider = Provider<NotificationService>((ref) {
  Box<dynamic>? box;
  try {
    if (Hive.isBoxOpen(PlatformNotificationService.notificationIdsBoxName)) {
      box = Hive.box(PlatformNotificationService.notificationIdsBoxName);
    }
  } catch (_) {}
  final service = PlatformNotificationService(
    notificationIdsBox: box,
    taskLookup: (taskId) {
      try {
        return ref
            .read(hiveLocalDataSourceProvider)
            .getTasks()
            .where((t) => t.id == taskId)
            .firstOrNull;
      } catch (_) {
        return null;
      }
    },
    instancesLookup: (taskId) {
      try {
        return ref
            .read(hiveLocalDataSourceProvider)
            .getInstances()
            .where((i) => i.scheduleId == taskId)
            .toList();
      } catch (_) {
        return const [];
      }
    },
  );
  ref.onDispose(() => service.dispose());
  return service;
});

/// Abstract contract for scheduling exact and zoned local push notifications.
abstract class NotificationService {
  Future<void> scheduleNotifications(TaskSchedule task);
  Future<void> cancelNotifications(String taskId);
  Future<void> cancelAllNotifications();
  Future<void> dispose();
}

/// Production implementation that delegates to `flutter_local_notifications` plugin
/// to schedule exact zoned alarms on Android and local notifications on iOS.
class PlatformNotificationService implements NotificationService {
  static const String notificationIdsBoxName = 'notificationIdsBox';
  static final int _currentRunId = DateTime.now().millisecondsSinceEpoch;
  final int _runId = _currentRunId;
  bool _isDisposed = false;
  bool _isInitialized = false;
  Future<void>? _initFuture;

  final FlutterLocalNotificationsPlugin _plugin;
  Box<dynamic>? _notificationIdsBox;
  final Map<String, List<Timer>> _webTimers = {};
  final Map<String, TaskSchedule> _scheduledTasks = {};
  final TaskSchedule? Function(String taskId)? _taskLookup;
  final List<TaskInstance> Function(String taskId)? _instancesLookup;
  final bool _isWeb;
  final void Function(String title, String body)? _onWebNotification;
  final Map<String, List<int>> _scheduledNotificationIds = {};

  PlatformNotificationService({
    FlutterLocalNotificationsPlugin? plugin,
    Box<dynamic>? notificationIdsBox,
    TaskSchedule? Function(String taskId)? taskLookup,
    List<TaskInstance> Function(String taskId)? instancesLookup,
    bool isWeb = kIsWeb,
    void Function(String title, String body)? onWebNotification,
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin(),
       _notificationIdsBox = notificationIdsBox,
       _taskLookup = taskLookup,
       _instancesLookup = instancesLookup,
       _isWeb = isWeb,
       _onWebNotification = onWebNotification {
    _loadTrackedNotificationIds();
    _initFuture = _initialize();
  }

  /// Exposes a read-only view of currently scheduled tasks.
  Map<String, TaskSchedule> get scheduledTasks =>
      Map.unmodifiable(_scheduledTasks);

  @visibleForTesting
  Map<String, List<Timer>> get webTimers => Map.unmodifiable(_webTimers);

  Box<dynamic>? _resolveNotificationIdsBox() {
    final current = _notificationIdsBox;
    if (current != null && current.isOpen) {
      return current;
    }
    try {
      if (Hive.isBoxOpen(notificationIdsBoxName)) {
        _notificationIdsBox = Hive.box<dynamic>(notificationIdsBoxName);
        return _notificationIdsBox;
      }
    } catch (_) {}
    _notificationIdsBox = null;
    return null;
  }

  void _loadTrackedNotificationIds() {
    final box = _resolveNotificationIdsBox();
    if (box != null && box.isOpen) {
      try {
        for (final key in box.keys) {
          final raw = box.get(key);
          if (raw != null) {
            final list = (raw as List).map((e) => (e as num).toInt()).toList();
            _scheduledNotificationIds[key.toString()] = list;
          }
        }
      } catch (e) {
        debugPrint(
          'PlatformNotificationService: Failed to load tracked notification IDs: $e',
        );
      }
    }
  }

  Future<Box<dynamic>?> _openNotificationIdsBox() {
    final completer = Completer<Box<dynamic>?>();
    runZonedGuarded(
      () async {
        try {
          final box = await Hive.openBox<dynamic>(notificationIdsBoxName);
          if (!completer.isCompleted) {
            completer.complete(box);
          }
        } catch (e) {
          debugPrint(
            'PlatformNotificationService: Hive storage not available for notification IDs, using in-memory tracking: $e',
          );
          if (!completer.isCompleted) {
            completer.complete(null);
          }
        }
      },
      (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.complete(null);
        }
      },
    );
    return completer.future;
  }

  Future<void> _initialize() async {
    if (_isDisposed || _runId != _currentRunId) return;

    if (_isWeb) {
      requestWebNotificationPermission();
      _isInitialized = true;
      return;
    }

    try {
      if (_notificationIdsBox == null || !_notificationIdsBox!.isOpen) {
        try {
          if (_isDisposed || _runId != _currentRunId) return;
          if (Hive.isBoxOpen(notificationIdsBoxName)) {
            _notificationIdsBox = Hive.box(notificationIdsBoxName);
          } else {
            _notificationIdsBox = await _openNotificationIdsBox();
          }
          if (_isDisposed || _runId != _currentRunId) return;
          _loadTrackedNotificationIds();
        } catch (e) {
          debugPrint(
            'PlatformNotificationService: Hive storage not available for notification IDs, using in-memory tracking: $e',
          );
        }
      }

      if (_isDisposed || _runId != _currentRunId) return;

      tz.initializeTimeZones();
      try {
        final tzInfo = await FlutterTimezone.getLocalTimezone();
        tz.setLocalLocation(tz.getLocation(tzInfo.identifier));
      } catch (e) {
        debugPrint(
          'PlatformNotificationService: Failed to set local location, defaulting to UTC: $e',
        );
        tz.setLocalLocation(tz.UTC);
      }

      if (_isDisposed || _runId != _currentRunId) return;

      const AndroidInitializationSettings initializationSettingsAndroid =
          AndroidInitializationSettings('@mipmap/ic_launcher');

      const DarwinInitializationSettings initializationSettingsDarwin =
          DarwinInitializationSettings();

      const LinuxInitializationSettings initializationSettingsLinux =
          LinuxInitializationSettings(defaultActionName: 'Open notification');

      const InitializationSettings initializationSettings =
          InitializationSettings(
            android: initializationSettingsAndroid,
            iOS: initializationSettingsDarwin,
            macOS: initializationSettingsDarwin,
            linux: initializationSettingsLinux,
          );

      final initialized = await _plugin.initialize(
        settings: initializationSettings,
      );
      if (_isDisposed || _runId != _currentRunId) return;
      _isInitialized = initialized ?? true;

      if (Platform.isAndroid) {
        final androidPlugin = _plugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        await androidPlugin?.requestNotificationsPermission();
        await androidPlugin?.requestExactAlarmsPermission();
      }
    } catch (e) {
      debugPrint('Failed to initialize platform notifications: $e');
    }
  }

  @override
  Future<void> scheduleNotifications(TaskSchedule task) async {
    await _initFuture;
    if (_isDisposed || _runId != _currentRunId || !_isInitialized) return;

    // First, cancel any existing notifications for this task to avoid duplicates
    await cancelNotifications(task.id);

    if (_isDisposed || _runId != _currentRunId || !_isInitialized) return;

    _scheduledTasks[task.id] = task;

    debugPrint(
      'PlatformNotificationService: Scheduling notifications for task: ${task.title} (ID: ${task.id})',
    );

    final taskId = task.id;
    final notifIds = <int>[];

    for (var i = 0; i < task.schedules.length; i++) {
      final s = task.schedules[i];
      if (s.notificationRelativeTimes.isEmpty) continue;

      for (var j = 0; j < s.notificationRelativeTimes.length; j++) {
        final notifRel = s.notificationRelativeTimes[j];
        if (_isWeb) {
          final scheduledDate = _calculateNextNotificationDateTimeForNotif(
            task,
            s,
            notifRel,
            j,
          );
          if (scheduledDate == null) continue;
          final delay = scheduledDate.difference(AppClock.now);
          if (delay.isNegative) continue;

          debugPrint(
            '  - [Web] Scheduling timer in ${delay.inMinutes} minutes at $scheduledDate',
          );
          final timer = Timer(delay, () {
            if (_isDisposed || _runId != _currentRunId) return;

            final currentTask =
                _taskLookup?.call(taskId) ?? _scheduledTasks[taskId];
            if (currentTask == null) return;

            final title = currentTask.title;
            final body = currentTask.description.isNotEmpty
                ? currentTask.description
                : 'Reminder for your task';

            showWebNotification(title, body);
            _onWebNotification?.call(title, body);

            // Reschedule for the next occurrence once it fires
            if (_isDisposed || _runId != _currentRunId) return;
            scheduleNotifications(currentTask);
          });

          _webTimers.putIfAbsent(taskId, () => []).add(timer);
        } else {
          final scheduledDate = _calculateNextNotificationDateTimeForNotif(
            task,
            s,
            notifRel,
            j,
          );
          if (scheduledDate == null) continue;
          final notifId = (task.id.hashCode + i * 100 + j) & 0x7FFFFFFF;
          tz.TZDateTime? tzDate;

          const notificationDetails = NotificationDetails(
            android: AndroidNotificationDetails(
              'task_reminders_channel',
              'TaskSchedule Reminders',
              channelDescription:
                  'Notifications for task occurrences and schedules',
              importance: Importance.max,
              priority: Priority.high,
            ),
            iOS: DarwinNotificationDetails(),
            macOS: DarwinNotificationDetails(),
          );
          try {
            tzDate = tz.TZDateTime.from(scheduledDate, tz.local);
            debugPrint(
              '  - [Android] Scheduling exact notification at $tzDate (ID: $notifId)',
            );
            await _plugin.zonedSchedule(
              id: notifId,
              title: task.title,
              body: task.description.isNotEmpty
                  ? task.description
                  : 'Reminder for your task',
              scheduledDate: tzDate,
              notificationDetails: notificationDetails,
              androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
            );
            notifIds.add(notifId);
          } catch (e) {
            if (tzDate == null) {
              debugPrint('Failed to convert scheduledDate to TZDateTime: $e');
              continue;
            }
            try {
              await _plugin.zonedSchedule(
                id: notifId,
                title: task.title,
                body: task.description.isNotEmpty
                    ? task.description
                    : 'Reminder for your task',
                scheduledDate: tzDate,
                notificationDetails: notificationDetails,
                androidScheduleMode: AndroidScheduleMode.inexact,
              );
              notifIds.add(notifId);
            } catch (ex) {
              debugPrint('Failed to schedule Android notification: $ex');
            }
          }
        }
      }
    }

    if (!_isWeb && notifIds.isNotEmpty) {
      _scheduledNotificationIds[task.id] = notifIds;
      final box = _resolveNotificationIdsBox();
      if (box != null && box.isOpen) {
        try {
          await box.put(task.id, notifIds);
        } catch (e) {
          debugPrint('Failed to persist notification IDs to Hive: $e');
        }
      }
    }
  }

  @override
  Future<void> cancelNotifications(String taskId) async {
    await _initFuture;
    if (_isDisposed || _runId != _currentRunId || !_isInitialized) return;

    debugPrint(
      'PlatformNotificationService: Cancelling notifications for task ID: $taskId',
    );

    _scheduledTasks.remove(taskId);

    if (_isWeb) {
      final timers = _webTimers.remove(taskId);
      if (timers != null) {
        for (final timer in timers) {
          timer.cancel();
        }
      }
    } else {
      List<int>? trackedIds = _scheduledNotificationIds[taskId];
      final readBox = _resolveNotificationIdsBox();
      if (trackedIds == null && readBox != null && readBox.isOpen) {
        try {
          final raw = readBox.get(taskId);
          if (raw != null) {
            trackedIds = (raw as List).map((e) => (e as num).toInt()).toList();
          }
        } catch (e) {
          debugPrint('Error reading notification IDs from Hive: $e');
        }
      }

      if (trackedIds != null && trackedIds.isNotEmpty) {
        for (final notifId in trackedIds) {
          try {
            await _plugin.cancel(id: notifId);
          } catch (e) {
            // Ignore
          }
        }
      } else {
        // Fallback for legacy tasks scheduled prior to tracking (i < 10, j < 5)
        for (var i = 0; i < 10; i++) {
          for (var j = 0; j < 5; j++) {
            final notifId = (taskId.hashCode + i * 100 + j) & 0x7FFFFFFF;
            try {
              await _plugin.cancel(id: notifId);
            } catch (e) {
              // Ignore
            }
          }
        }
      }

      _scheduledNotificationIds.remove(taskId);
      final writeBox = _resolveNotificationIdsBox();
      if (writeBox != null && writeBox.isOpen) {
        try {
          await writeBox.delete(taskId);
        } catch (e) {
          // Ignore
        }
      }
    }
  }

  @override
  Future<void> cancelAllNotifications() async {
    await _initFuture;
    if (_isDisposed || _runId != _currentRunId || !_isInitialized) return;

    debugPrint('PlatformNotificationService: Cancelling all notifications');

    _scheduledTasks.clear();

    if (_isWeb) {
      for (final timers in _webTimers.values) {
        for (final timer in timers) {
          timer.cancel();
        }
      }
      _webTimers.clear();
    } else {
      _scheduledNotificationIds.clear();
      final box = _resolveNotificationIdsBox();
      if (box != null && box.isOpen) {
        try {
          await box.clear();
        } catch (e) {
          // Ignore
        }
      }
      try {
        await _plugin.cancelAll();
      } catch (e) {
        debugPrint('Failed to cancel all platform notifications: $e');
      }
    }
  }

  DateTime? _calculateNextNotificationDateTimeForNotif(
    TaskSchedule task,
    TaskScheduleRule s,
    RelativeTime notifRel, [
    int notifIndex = 0,
  ]) {
    final now = AppClock.now;
    final today = CivilDay.fromDateTime(now);
    final taskInstances = _instancesLookup?.call(task.id) ?? const [];
    final ruleInstances = taskInstances
        .where(
          (i) =>
              i.ruleId == s.id ||
              (i.ruleId.isEmpty && task.schedules.indexOf(s) == 0),
        )
        .toList();

    final resolvedDays = <CivilDay>{};
    final pendingInstances = <TaskInstance>[];
    for (final inst in ruleInstances) {
      if (inst.status == TaskStatus.pending) {
        pendingInstances.add(inst);
      } else {
        resolvedDays.add(inst.scheduledDate);
      }
    }

    if (pendingInstances.isNotEmpty) {
      pendingInstances.sort(
        (a, b) => a.scheduledDate.compareTo(b.scheduledDate),
      );
      for (final inst in pendingInstances) {
        final effectiveNotifRel =
            notifIndex < inst.notificationRelativeTimes.length
            ? inst.notificationRelativeTimes[notifIndex]
            : (s.schedulingPolicy is CompletionRelativePolicy
                  ? SchedulerEngine.shiftRelativeToStart(
                      notifRel,
                      s,
                      s.schedulingPolicy as CompletionRelativePolicy,
                      inst.scheduledDate,
                    )
                  : notifRel);
        final occurrenceDateTime = effectiveNotifRel.referenceTo(
          inst.scheduledDate,
        );
        if (occurrenceDateTime.isAfter(now)) {
          return occurrenceDateTime;
        }
      }
      if (s.schedulingPolicy is CompletionRelativePolicy) {
        return null;
      }
    }

    final fromDate =
        (s.schedulingPolicy is CompletionRelativePolicy ||
            notifRel.dayOffset <= 0)
        ? today
        : today.addDays(-notifRel.dayOffset);
    final upcomingDays = const SchedulerEngine().projectUpcomingOccurrences(
      task,
      s,
      fromDate,
      existingInstances: taskInstances,
      count: 10,
    );

    for (final day in upcomingDays) {
      if (resolvedDays.contains(day)) continue;
      final effectiveNotifRel = s.schedulingPolicy is CompletionRelativePolicy
          ? SchedulerEngine.shiftRelativeToStart(
              notifRel,
              s,
              s.schedulingPolicy as CompletionRelativePolicy,
              day,
            )
          : notifRel;
      final occurrenceDateTime = effectiveNotifRel.referenceTo(day);
      if (occurrenceDateTime.isAfter(now)) {
        return occurrenceDateTime;
      }
    }

    return null;
  }

  @override
  Future<void> dispose() async {
    _isDisposed = true;
    debugPrint(
      'PlatformNotificationService: Disposing and cancelling active web timers',
    );
    _scheduledTasks.clear();
    for (final timers in _webTimers.values) {
      for (final timer in timers) {
        timer.cancel();
      }
    }
    _webTimers.clear();
    final initFuture = _initFuture;
    if (initFuture != null) {
      try {
        await initFuture;
      } catch (_) {}
    }
    _notificationIdsBox = null;
  }
}

/// Simulated Notification Service that prints log statements to debug console
/// and tracks all scheduled tasks in-memory for testing and local verification.
class LoggingNotificationService implements NotificationService {
  final Map<String, TaskSchedule> _scheduledTasks = {};

  /// Exposes a read-only view of currently scheduled tasks.
  Map<String, TaskSchedule> get scheduledTasks =>
      Map.unmodifiable(_scheduledTasks);

  @override
  Future<void> scheduleNotifications(TaskSchedule task) async {
    _scheduledTasks[task.id] = task;
    debugPrint(
      'Scheduling notifications for task: ${task.title} (ID: ${task.id})',
    );
    for (var i = 0; i < task.schedules.length; i++) {
      final s = task.schedules[i];
      if (s.notificationRelativeTimes.isNotEmpty) {
        for (var j = 0; j < s.notificationRelativeTimes.length; j++) {
          final notif = s.notificationRelativeTimes[j];
          debugPrint(
            '  - Scheduled occurrence reminder #$i at offset ${notif.dayOffset} time ${notif.time.hour.toString().padLeft(2, '0')}:${notif.time.minute.toString().padLeft(2, '0')}',
          );
        }
      } else {
        debugPrint('  - Occurrence #$i: No custom notification configured');
      }
    }
  }

  @override
  Future<void> cancelNotifications(String taskId) async {
    _scheduledTasks.remove(taskId);
    debugPrint('Cancelling all notifications for task ID: $taskId');
  }

  @override
  Future<void> cancelAllNotifications() async {
    clear();
    debugPrint('Cancelling all logging notifications');
  }

  /// Clears all scheduled tasks in memory.
  void clear() {
    _scheduledTasks.clear();
  }

  @override
  Future<void> dispose() async {
    clear();
  }
}
