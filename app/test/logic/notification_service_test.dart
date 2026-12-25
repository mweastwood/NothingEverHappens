import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:hive/hive.dart';
import 'package:nothing_ever_happens/logic/hive_local_data_source.dart';
import 'package:nothing_ever_happens/logic/notification_action_handler.dart';
import 'package:nothing_ever_happens/logic/notification_service.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/app_clock.dart';
import 'package:timezone/data/latest.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

class FakeFlutterLocalNotificationsPlugin extends Fake
    implements FlutterLocalNotificationsPlugin {
  bool initialized = false;
  bool wasInitializedWhenScheduled = false;
  bool wasInitializedWhenCancelled = false;
  Future<void>? initDelay;
  InitializationSettings? initSettings;
  DidReceiveNotificationResponseCallback? capturedNotificationResponseCallback;
  DidReceiveBackgroundNotificationResponseCallback?
  capturedBackgroundResponseCallback;
  NotificationAppLaunchDetails? launchDetails;
  final List<Map<String, dynamic>> scheduled = [];
  final List<int> cancelled = [];
  bool cancelAllCalled = false;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async {
    if (initDelay != null) {
      await initDelay;
    }
    initialized = true;
    initSettings = settings;
    capturedNotificationResponseCallback = onDidReceiveNotificationResponse;
    capturedBackgroundResponseCallback =
        onDidReceiveBackgroundNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async {
    return launchDetails;
  }

  @override
  Future<void> zonedSchedule({
    required int id,
    String? title,
    String? body,
    required tz.TZDateTime scheduledDate,
    required NotificationDetails notificationDetails,
    required AndroidScheduleMode androidScheduleMode,
    String? payload,
    DateTimeComponents? matchDateTimeComponents,
  }) async {
    wasInitializedWhenScheduled = initialized;
    scheduled.add({
      'id': id,
      'title': title,
      'body': body,
      'scheduledDate': scheduledDate,
      'notificationDetails': notificationDetails,
      'androidScheduleMode': androidScheduleMode,
      'payload': payload,
    });
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    wasInitializedWhenCancelled = initialized;
    cancelled.add(id);
  }

  @override
  Future<void> cancelAll() async {
    cancelAllCalled = true;
  }

  FakeAndroidFlutterLocalNotificationsPlugin? androidImplementation;

  @override
  T? resolvePlatformSpecificImplementation<
    T extends FlutterLocalNotificationsPlatform
  >() {
    if (T == AndroidFlutterLocalNotificationsPlugin) {
      return (androidImplementation ??=
              FakeAndroidFlutterLocalNotificationsPlugin())
          as T;
    }
    return null;
  }
}

class FakeAndroidFlutterLocalNotificationsPlugin extends Fake
    implements AndroidFlutterLocalNotificationsPlugin {
  bool requestNotificationsPermissionCalled = false;
  bool requestExactAlarmsPermissionCalled = false;

  @override
  Future<bool?> requestNotificationsPermission() async {
    requestNotificationsPermissionCalled = true;
    return true;
  }

  @override
  Future<bool?> requestExactAlarmsPermission() async {
    requestExactAlarmsPermissionCalled = true;
    return true;
  }
}

class FakeBox<T> extends Fake implements Box<T> {
  final Map<dynamic, T> _storage = {};
  final bool _isOpen = true;

  @override
  bool get isOpen => _isOpen;

  @override
  Iterable<dynamic> get keys => _storage.keys;

  @override
  Iterable<T> get values => _storage.values;

  @override
  T? get(dynamic key, {T? defaultValue}) =>
      _storage.containsKey(key) ? _storage[key] : defaultValue;

  @override
  Future<void> put(dynamic key, T value) async {
    _storage[key] = value;
  }

  @override
  Future<void> delete(dynamic key) async {
    _storage.remove(key);
  }

  @override
  Future<int> clear() async {
    final count = _storage.length;
    _storage.clear();
    return count;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    tz.initializeTimeZones();
  });

  group('PlatformNotificationService Unit Tests', () {
    late FakeFlutterLocalNotificationsPlugin mockPlugin;
    late PlatformNotificationService notificationService;

    setUp(() {
      mockPlugin = FakeFlutterLocalNotificationsPlugin();
      notificationService = PlatformNotificationService(plugin: mockPlugin);
    });

    tearDown(() async {
      await notificationService.dispose();
    });

    final testTask = TaskSchedule(
      id: 'task-notif-test',
      title: 'Zoned Test TaskSchedule',
      description: 'Running unit tests',
      schedules: [
        DailySchedule(
          startDate: const CivilDay(year: 2024, month: 1, day: 1),
          interval: 1,
          startRelativeTime: const RelativeTime(
            dayOffset: 0,
            hour: 9,
            minute: 0,
          ),
          dueRelativeTime: const RelativeTime(
            dayOffset: 0,
            hour: 17,
            minute: 0,
          ),
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 8, minute: 30),
          ],
        ),
      ],
    );

    test(
      'scheduleNotifications schedules exact zoned notification via plugin',
      () async {
        await notificationService.scheduleNotifications(testTask);

        expect(mockPlugin.scheduled.length, 1);
        final notif = mockPlugin.scheduled.first;
        expect(notif['title'], 'Zoned Test TaskSchedule');
        expect(notif['body'], 'Running unit tests');
        expect(
          notif['androidScheduleMode'],
          AndroidScheduleMode.exactAllowWhileIdle,
        );
        expect(notif['scheduledDate'], isA<tz.TZDateTime>());
      },
    );

    test(
      'scheduleNotifications schedules multiple exact zoned notifications via plugin with unique IDs',
      () async {
        final multiNotifTask = TaskSchedule(
          id: 'task-notif-multi-test',
          title: 'Multi Notif Task',
          description: 'Testing multiple reminders',
          schedules: [
            DailySchedule(
              startDate: const CivilDay(year: 2024, month: 1, day: 1),
              interval: 1,
              startRelativeTime: const RelativeTime(
                dayOffset: 0,
                hour: 9,
                minute: 0,
              ),
              dueRelativeTime: const RelativeTime(
                dayOffset: 0,
                hour: 17,
                minute: 0,
              ),
              notificationRelativeTimes: const [
                RelativeTime(dayOffset: -1, hour: 18, minute: 0),
                RelativeTime(dayOffset: 0, hour: 8, minute: 30),
                RelativeTime(dayOffset: 0, hour: 12, minute: 0),
              ],
            ),
          ],
        );

        await notificationService.scheduleNotifications(multiNotifTask);

        // Should schedule exactly 3 notifications
        expect(mockPlugin.scheduled.length, 3);

        // Check each has a unique ID
        final ids = mockPlugin.scheduled.map((n) => n['id'] as int).toList();
        expect(ids.toSet().length, 3);

        // Verify the expected notification relative times mapped to TZDateTimes
        final scheduledDates = mockPlugin.scheduled
            .map(
              (n) => DateTime.fromMillisecondsSinceEpoch(
                (n['scheduledDate'] as tz.TZDateTime).millisecondsSinceEpoch,
              ),
            )
            .toList();
        expect(scheduledDates[0].hour, 18);
        expect(scheduledDates[1].hour, 8);
        expect(scheduledDates[1].minute, 30);
        expect(scheduledDates[2].hour, 12);
      },
    );

    test(
      'cancelNotifications cancels scheduled notifications via plugin',
      () async {
        await notificationService.cancelNotifications(testTask.id);

        // Untracked/legacy task falls back to cancelling 50 slot IDs (10 rules * 5 notification slots each)
        expect(mockPlugin.cancelled.length, 50);
      },
    );

    test(
      'tracks scheduled tasks in scheduledTasks and clears on cancel/dispose',
      () async {
        await notificationService.scheduleNotifications(testTask);
        expect(
          notificationService.scheduledTasks.containsKey(testTask.id),
          true,
        );
        expect(
          notificationService.scheduledTasks[testTask.id]?.title,
          'Zoned Test TaskSchedule',
        );

        final updatedTask = TaskSchedule(
          id: testTask.id,
          title: 'Updated Task Title',
          description: 'Updated Description',
          schedules: testTask.schedules,
        );
        await notificationService.scheduleNotifications(updatedTask);
        expect(
          notificationService.scheduledTasks[testTask.id]?.title,
          'Updated Task Title',
        );

        await notificationService.cancelNotifications(testTask.id);
        expect(
          notificationService.scheduledTasks.containsKey(testTask.id),
          false,
        );

        await notificationService.scheduleNotifications(testTask);
        expect(
          notificationService.scheduledTasks.containsKey(testTask.id),
          true,
        );

        await notificationService.cancelAllNotifications();
        expect(notificationService.scheduledTasks.isEmpty, true);
      },
    );

    test(
      'scheduleNotifications and cancelNotifications handle >10 schedule rules without bounds truncating',
      () async {
        final rules = List.generate(
          15,
          (index) => DailySchedule(
            startDate: const CivilDay(year: 2024, month: 1, day: 1),
            interval: index + 1,
            startRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 9,
              minute: 0,
            ),
            dueRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 17,
              minute: 0,
            ),
            notificationRelativeTimes: const [
              RelativeTime(dayOffset: 0, hour: 8, minute: 0),
            ],
          ),
        );

        final largeRulesTask = TaskSchedule(
          id: 'task-large-rules',
          title: 'Large Rules Task',
          description: 'Testing >10 schedule rules',
          schedules: rules,
        );

        await notificationService.scheduleNotifications(largeRulesTask);
        expect(mockPlugin.scheduled.length, 15);

        final scheduledIds = mockPlugin.scheduled
            .map((n) => n['id'] as int)
            .toList();
        expect(scheduledIds.length, 15);

        mockPlugin.cancelled.clear();
        await notificationService.cancelNotifications(largeRulesTask.id);

        expect(mockPlugin.cancelled.length, 15);
        expect(mockPlugin.cancelled, containsAll(scheduledIds));
      },
    );

    test(
      'scheduleNotifications and cancelNotifications handle >5 notification relative times per rule',
      () async {
        final notifTimes = List.generate(
          8,
          (index) => RelativeTime(dayOffset: 0, hour: 6 + index, minute: 0),
        );

        final manyNotifsTask = TaskSchedule(
          id: 'task-many-notifs',
          title: 'Many Notifs Task',
          description: 'Testing >5 notification times',
          schedules: [
            DailySchedule(
              startDate: const CivilDay(year: 2024, month: 1, day: 1),
              interval: 1,
              startRelativeTime: const RelativeTime(
                dayOffset: 0,
                hour: 9,
                minute: 0,
              ),
              dueRelativeTime: const RelativeTime(
                dayOffset: 0,
                hour: 17,
                minute: 0,
              ),
              notificationRelativeTimes: notifTimes,
            ),
          ],
        );

        await notificationService.scheduleNotifications(manyNotifsTask);
        expect(mockPlugin.scheduled.length, 8);

        final scheduledIds = mockPlugin.scheduled
            .map((n) => n['id'] as int)
            .toList();
        expect(scheduledIds.length, 8);

        mockPlugin.cancelled.clear();
        await notificationService.cancelNotifications(manyNotifsTask.id);

        expect(mockPlugin.cancelled.length, 8);
        expect(mockPlugin.cancelled, containsAll(scheduledIds));
      },
    );

    test(
      'cancelAllNotifications clears tracked IDs and invokes plugin cancelAll',
      () async {
        await notificationService.scheduleNotifications(testTask);
        expect(mockPlugin.scheduled.length, 1);

        await notificationService.cancelAllNotifications();
        expect(mockPlugin.cancelAllCalled, true);

        mockPlugin.cancelled.clear();
        // Cancelling after cancelAll will not find tracked IDs, falling back to legacy 50 slots
        await notificationService.cancelNotifications(testTask.id);
        expect(mockPlugin.cancelled.length, 50);
      },
    );

    test(
      'PlatformNotificationService persists and restores notification IDs from Hive box',
      () async {
        final fakeBox = FakeBox<dynamic>();
        final serviceWithBox = PlatformNotificationService(
          plugin: mockPlugin,
          notificationIdsBox: fakeBox,
        );

        await serviceWithBox.scheduleNotifications(testTask);
        expect(fakeBox.get(testTask.id), isNotNull);

        final persistedIds = (fakeBox.get(testTask.id) as List)
            .cast<int>()
            .toList();
        expect(persistedIds.length, 1);

        // Instantiate new service with same box
        final restoredService = PlatformNotificationService(
          plugin: mockPlugin,
          notificationIdsBox: fakeBox,
        );

        mockPlugin.cancelled.clear();
        await restoredService.cancelNotifications(testTask.id);

        expect(mockPlugin.cancelled.length, 1);
        expect(mockPlugin.cancelled.first, persistedIds.first);
        expect(fakeBox.get(testTask.id), isNull);

        await serviceWithBox.dispose();
        await restoredService.dispose();
      },
    );

    test(
      'Fake plugin resolves Android implementation and registers permissions',
      () async {
        final androidPlugin = mockPlugin
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        expect(androidPlugin, isNotNull);

        final notifGranted = await androidPlugin!
            .requestNotificationsPermission();
        final exactGranted = await androidPlugin.requestExactAlarmsPermission();

        expect(notifGranted, true);
        expect(exactGranted, true);
        expect(
          mockPlugin
              .androidImplementation!
              .requestNotificationsPermissionCalled,
          true,
        );
        expect(
          mockPlugin.androidImplementation!.requestExactAlarmsPermissionCalled,
          true,
        );
      },
    );

    test(
      'initialize passes InitializationSettings with Android, iOS, macOS, and Linux settings',
      () async {
        // Wait for async _initialize() to complete
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(mockPlugin.initialized, isTrue);
        expect(mockPlugin.initSettings, isNotNull);
        expect(
          mockPlugin.initSettings!.android,
          isA<AndroidInitializationSettings>(),
        );
        expect(
          mockPlugin.initSettings!.iOS,
          isA<DarwinInitializationSettings>(),
        );
        expect(
          mockPlugin.initSettings!.macOS,
          isA<DarwinInitializationSettings>(),
        );
        expect(
          mockPlugin.initSettings!.linux,
          isA<LinuxInitializationSettings>(),
        );
      },
    );

    test(
      'scheduleNotifications passes NotificationDetails with Android, iOS, and macOS details',
      () async {
        await notificationService.scheduleNotifications(testTask);

        expect(mockPlugin.scheduled.length, 1);
        final details =
            mockPlugin.scheduled.first['notificationDetails']
                as NotificationDetails;
        expect(details.android, isA<AndroidNotificationDetails>());
        expect(details.iOS, isA<DarwinNotificationDetails>());
        expect(details.macOS, isA<DarwinNotificationDetails>());
      },
    );

    test(
      'HiveLocalDataSource.init and PlatformNotificationService open notificationIdsBoxName',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'notif_hive_test',
        );
        addTearDown(() async {
          await Hive.close();
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (MethodCall methodCall) async {
                if (methodCall.method == 'getApplicationDocumentsDirectory') {
                  return tempDir.path;
                }
                return null;
              },
            );

        final dataSource = HiveLocalDataSource();
        addTearDown(dataSource.dispose);
        await dataSource.init();

        expect(
          Hive.isBoxOpen(PlatformNotificationService.notificationIdsBoxName),
          isTrue,
        );

        // Also verify PlatformNotificationService opens notificationIdsBoxName when closed
        await Hive.box(
          PlatformNotificationService.notificationIdsBoxName,
        ).close();
        expect(
          Hive.isBoxOpen(PlatformNotificationService.notificationIdsBoxName),
          isFalse,
        );

        final service = PlatformNotificationService(plugin: mockPlugin);
        addTearDown(service.dispose);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(
          Hive.isBoxOpen(PlatformNotificationService.notificationIdsBoxName),
          isTrue,
        );
      },
    );

    test(
      'scheduleNotifications and cancelNotifications await async initialization before invoking plugin',
      () async {
        final delayedPlugin = FakeFlutterLocalNotificationsPlugin()
          ..initDelay = Future<void>.delayed(const Duration(milliseconds: 30));
        final immediateService = PlatformNotificationService(
          plugin: delayedPlugin,
        );
        addTearDown(immediateService.dispose);

        // Immediately call scheduleNotifications before _initialize completes
        expect(delayedPlugin.initialized, isFalse);
        await immediateService.scheduleNotifications(testTask);

        expect(delayedPlugin.initialized, isTrue);
        expect(delayedPlugin.wasInitializedWhenScheduled, isTrue);
        expect(delayedPlugin.scheduled, hasLength(1));

        // Also verify immediate cancelNotifications on a freshly constructed service
        final delayedCancelPlugin = FakeFlutterLocalNotificationsPlugin()
          ..initDelay = Future<void>.delayed(const Duration(milliseconds: 30));
        final immediateCancelService = PlatformNotificationService(
          plugin: delayedCancelPlugin,
        );
        addTearDown(immediateCancelService.dispose);

        expect(delayedCancelPlugin.initialized, isFalse);
        await immediateCancelService.cancelNotifications(testTask.id);

        expect(delayedCancelPlugin.initialized, isTrue);
        expect(delayedCancelPlugin.wasInitializedWhenCancelled, isTrue);
        expect(delayedCancelPlugin.cancelled, isNotEmpty);
      },
    );
  });

  group('PlatformNotificationService Web Timer Tests', () {
    late List<Map<String, String>> firedNotifications;
    late PlatformNotificationService webNotificationService;

    setUp(() {
      firedNotifications = [];
    });

    tearDown(() async {
      await webNotificationService.dispose();
    });

    final webTask = TaskSchedule(
      id: 'web-task-1',
      title: 'Initial Web Task',
      description: 'Initial Description',
      schedules: [
        DailySchedule(
          startDate: const CivilDay(year: 2024, month: 1, day: 1),
          interval: 1,
          startRelativeTime: const RelativeTime(
            dayOffset: 0,
            hour: 0,
            minute: 0,
          ),
          dueRelativeTime: const RelativeTime(
            dayOffset: 0,
            hour: 23,
            minute: 59,
          ),
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 23, minute: 59),
          ],
        ),
      ],
    );

    test('registers web timers and tracks scheduled task', () async {
      webNotificationService = PlatformNotificationService(
        isWeb: true,
        onWebNotification: (title, body) {
          firedNotifications.add({'title': title, 'body': body});
        },
      );

      await webNotificationService.scheduleNotifications(webTask);

      expect(
        webNotificationService.scheduledTasks.containsKey(webTask.id),
        true,
      );
      expect(webNotificationService.webTimers.containsKey(webTask.id), true);
      expect(webNotificationService.webTimers[webTask.id]!.isNotEmpty, true);
    });

    test(
      'cancelNotifications cancels timers and removes task from map',
      () async {
        webNotificationService = PlatformNotificationService(isWeb: true);

        await webNotificationService.scheduleNotifications(webTask);
        expect(webNotificationService.webTimers.containsKey(webTask.id), true);
        expect(
          webNotificationService.scheduledTasks.containsKey(webTask.id),
          true,
        );

        await webNotificationService.cancelNotifications(webTask.id);
        expect(webNotificationService.webTimers.containsKey(webTask.id), false);
        expect(
          webNotificationService.scheduledTasks.containsKey(webTask.id),
          false,
        );
      },
    );

    test('cancelAllNotifications clears all web timers and tasks', () async {
      webNotificationService = PlatformNotificationService(isWeb: true);

      await webNotificationService.scheduleNotifications(webTask);
      expect(webNotificationService.webTimers.isNotEmpty, true);
      expect(webNotificationService.scheduledTasks.isNotEmpty, true);

      await webNotificationService.cancelAllNotifications();
      expect(webNotificationService.webTimers.isEmpty, true);
      expect(webNotificationService.scheduledTasks.isEmpty, true);
    });

    test('dispose cancels all timers and clears scheduled tasks', () async {
      webNotificationService = PlatformNotificationService(isWeb: true);

      await webNotificationService.scheduleNotifications(webTask);
      expect(webNotificationService.webTimers.isNotEmpty, true);
      expect(webNotificationService.scheduledTasks.isNotEmpty, true);

      await webNotificationService.dispose();
      expect(webNotificationService.webTimers.isEmpty, true);
      expect(webNotificationService.scheduledTasks.isEmpty, true);
    });

    test(
      'rescheduling cancels old timers before registering new timers',
      () async {
        webNotificationService = PlatformNotificationService(isWeb: true);

        await webNotificationService.scheduleNotifications(webTask);
        final initialTimers = List.of(
          webNotificationService.webTimers[webTask.id]!,
        );
        expect(initialTimers.length, 1);

        final updatedTask = TaskSchedule(
          id: webTask.id,
          title: 'Updated Web Task Title',
          description: 'Updated Description',
          schedules: webTask.schedules,
        );

        await webNotificationService.scheduleNotifications(updatedTask);
        expect(
          webNotificationService.scheduledTasks[webTask.id]?.title,
          'Updated Web Task Title',
        );
        final newTimers = webNotificationService.webTimers[webTask.id]!;
        expect(newTimers.length, 1);
        expect(identical(initialTimers.first, newTimers.first), false);
      },
    );

    test('dynamic lookup via taskLookup resolves current task state', () async {
      TaskSchedule? dynamicTask = webTask;
      webNotificationService = PlatformNotificationService(
        isWeb: true,
        taskLookup: (taskId) => dynamicTask,
        onWebNotification: (title, body) {
          firedNotifications.add({'title': title, 'body': body});
        },
      );

      await webNotificationService.scheduleNotifications(webTask);
      expect(
        webNotificationService.scheduledTasks.containsKey(webTask.id),
        true,
      );

      // Simulate task deletion in external store
      dynamicTask = null;
      // When taskLookup returns null and scheduledTasks has the entry or is cancelled,
      // taskLookup takes precedence or fallback to scheduledTasks
      expect(webNotificationService.scheduledTasks[webTask.id], isNotNull);
    });
  });

  group('PlatformNotificationService Policy & Instance-Aware Scheduling', () {
    late FakeFlutterLocalNotificationsPlugin mockPlugin;

    setUp(() {
      mockPlugin = FakeFlutterLocalNotificationsPlugin();
      AppClock.reset();
    });

    tearDown(() {
      AppClock.reset();
    });

    test(
      'schedules notification for CompletionRelativePolicy based on pending/completed instances',
      () async {
        AppClock.setMockTime(DateTime(2026, 8, 10, 10, 0));
        final crRule = DailySchedule(
          id: 'R-cr-notif',
          startDate: const CivilDay(year: 2026, month: 8, day: 1),
          interval: 3,
          schedulingPolicy: const CompletionRelativePolicy(
            interval: Duration(days: 3),
            targetHour: 9,
            targetMinute: 0,
          ),
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 9, minute: 0),
          ],
        );
        final task = TaskSchedule(
          id: 'S-cr-notif',
          title: 'Completion Relative Task',
          description: '',
          schedules: [crRule],
        );

        final instances = <TaskInstance>[
          TaskInstance(
            id: 'I-cr-pending',
            scheduleId: task.id,
            ruleId: crRule.id,
            title: task.title,
            description: '',
            scheduledDate: const CivilDay(year: 2026, month: 8, day: 13),
            startRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 9,
              minute: 0,
            ),
            dueRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 17,
              minute: 0,
            ),
            status: TaskStatus.pending,
          ),
        ];

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => instances,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final scheduledDate = DateTime.fromMillisecondsSinceEpoch(
          (mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime)
              .millisecondsSinceEpoch,
        );
        expect(scheduledDate.year, 2026);
        expect(scheduledDate.month, 8);
        expect(scheduledDate.day, 13);
        expect(scheduledDate.hour, 9);
        expect(scheduledDate.minute, 0);
      },
    );

    test(
      'skips already-completed today occurrence and schedules notification for next occurrence',
      () async {
        AppClock.setMockTime(DateTime(2026, 8, 10, 8, 0));
        final dailyRule = DailySchedule(
          id: 'R-daily-skip-completed',
          startDate: const CivilDay(year: 2026, month: 8, day: 1),
          interval: 1,
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 9, minute: 0),
          ],
        );
        final task = TaskSchedule(
          id: 'S-daily-skip-completed',
          title: 'Daily Task',
          description: '',
          schedules: [dailyRule],
        );

        // Today (Aug 10) is already completed at 8:00 AM, even though notification time is 9:00 AM
        final instances = <TaskInstance>[
          TaskInstance(
            id: 'I-aug-10',
            scheduleId: task.id,
            ruleId: dailyRule.id,
            title: task.title,
            description: '',
            scheduledDate: const CivilDay(year: 2026, month: 8, day: 10),
            startRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 7,
              minute: 0,
            ),
            dueRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 17,
              minute: 0,
            ),
            status: TaskStatus.completed,
            completedAt: DateTime(2026, 8, 10, 8, 0),
          ),
        ];

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => instances,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final scheduledDate = DateTime.fromMillisecondsSinceEpoch(
          (mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime)
              .millisecondsSinceEpoch,
        );
        // Must schedule for Aug 11 at 9:00 AM, NOT Aug 10 at 9:00 AM!
        expect(scheduledDate.year, 2026);
        expect(scheduledDate.month, 8);
        expect(scheduledDate.day, 11);
        expect(scheduledDate.hour, 9);
        expect(scheduledDate.minute, 0);
      },
    );

    test(
      'schedules notification accurately for multi-year YearlySchedule beyond 365 days',
      () async {
        AppClock.setMockTime(DateTime(2026, 8, 10, 10, 0));
        final yearlyRule = YearlySchedule(
          id: 'R-yearly-2yr',
          startDate: const CivilDay(year: 2026, month: 1, day: 15),
          interval: 2,
          month: 1,
          day: 15,
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 9, minute: 0),
          ],
        );
        final task = TaskSchedule(
          id: 'S-yearly-2yr',
          title: 'Biennial Task',
          description: '',
          schedules: [yearlyRule],
        );

        final service = PlatformNotificationService(plugin: mockPlugin);
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final scheduledDate = DateTime.fromMillisecondsSinceEpoch(
          (mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime)
              .millisecondsSinceEpoch,
        );
        expect(scheduledDate.year, 2028);
        expect(scheduledDate.month, 1);
        expect(scheduledDate.day, 15);
        expect(scheduledDate.hour, 9);
        expect(scheduledDate.minute, 0);
      },
    );

    test(
      'past OneOffSchedule does NOT schedule a spurious +24h fallback notification',
      () async {
        AppClock.setMockTime(DateTime(2026, 8, 10, 12, 0));
        final pastOneOff = OneOffSchedule(
          id: 'R-past-oneoff',
          date: const CivilDay(year: 2026, month: 8, day: 10),
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 9, minute: 0),
          ],
        );
        final task = TaskSchedule(
          id: 'S-past-oneoff',
          title: 'Past One-Off Task',
          description: '',
          schedules: [pastOneOff],
        );

        final service = PlatformNotificationService(plugin: mockPlugin);
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, isEmpty);
      },
    );

    test(
      'CompletionRelativePolicy with pending instance whose notification time is in the past does NOT schedule future hypothetical occurrence',
      () async {
        AppClock.setMockTime(DateTime(2026, 8, 10, 12, 0));
        final crRule = DailySchedule(
          id: 'R-cr-past-notif',
          startDate: const CivilDay(year: 2026, month: 8, day: 1),
          interval: 3,
          schedulingPolicy: const CompletionRelativePolicy(
            interval: Duration(days: 3),
            targetHour: 9,
            targetMinute: 0,
          ),
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: 0, hour: 9, minute: 0),
          ],
        );
        final task = TaskSchedule(
          id: 'S-cr-past-notif',
          title: 'Overdue CR Task',
          description: '',
          schedules: [crRule],
        );

        final instances = <TaskInstance>[
          TaskInstance(
            id: 'I-cr-pending-today',
            scheduleId: task.id,
            ruleId: crRule.id,
            title: task.title,
            description: '',
            scheduledDate: const CivilDay(year: 2026, month: 8, day: 10),
            startRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 9,
              minute: 0,
            ),
            dueRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 17,
              minute: 0,
            ),
            status: TaskStatus.pending,
          ),
        ];

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => instances,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, isEmpty);
      },
    );

    test(
      'CompletionRelativePolicy uses shifted instance notificationRelativeTimes instead of unshifted rule notificationRelativeTimes',
      () async {
        AppClock.setMockTime(DateTime(2026, 8, 10, 8, 0));
        addTearDown(AppClock.reset);

        final crRule = DailySchedule(
          id: 'R-cr-shifted-notif',
          startDate: const CivilDay(year: 2026, month: 8, day: 10),
          interval: 3,
          startRelativeTime: const RelativeTime(
            dayOffset: -1,
            hour: 9,
            minute: 0,
          ),
          dueRelativeTime: const RelativeTime(
            dayOffset: 0,
            hour: 17,
            minute: 0,
          ),
          schedulingPolicy: const CompletionRelativePolicy(
            interval: Duration(days: 3),
            targetHour: 9,
            targetMinute: 0,
          ),
          notificationRelativeTimes: const [
            RelativeTime(dayOffset: -1, hour: 10, minute: 0),
          ],
        );
        final task = TaskSchedule(
          id: 'S-cr-shifted-notif',
          title: 'Shifted Notif CR Task',
          description: '',
          schedules: [crRule],
        );

        final instances = <TaskInstance>[
          TaskInstance(
            id: 'I-cr-shifted',
            scheduleId: task.id,
            ruleId: crRule.id,
            title: task.title,
            description: '',
            scheduledDate: const CivilDay(year: 2026, month: 8, day: 10),
            startRelativeTime: const RelativeTime(
              dayOffset: 0,
              hour: 9,
              minute: 0,
            ),
            dueRelativeTime: const RelativeTime(
              dayOffset: 1,
              hour: 17,
              minute: 0,
            ),
            notificationRelativeTimes: const [
              RelativeTime(dayOffset: 0, hour: 10, minute: 0),
            ],
            status: TaskStatus.pending,
          ),
        ];

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => instances,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final scheduledDate = DateTime.fromMillisecondsSinceEpoch(
          (mockPlugin.scheduled.single['scheduledDate'] as tz.TZDateTime)
              .millisecondsSinceEpoch,
        );
        expect(scheduledDate.year, 2026);
        expect(scheduledDate.month, 8);
        expect(scheduledDate.day, 10);
        expect(scheduledDate.hour, 10);
        expect(scheduledDate.minute, 0);
      },
    );

    test(
      'dispose awaits in-flight _initialize so teardown does not race Hive box closure',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('notif_race');
        addTearDown(() async {
          await Hive.close();
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        });
        Hive.init(tempDir.path);

        final initCompleter = Completer<void>();
        final delayedPlugin = FakeFlutterLocalNotificationsPlugin()
          ..initDelay = initCompleter.future;

        final service = PlatformNotificationService(plugin: delayedPlugin);

        // Allow _initialize() to finish opening Hive / timezone lookup and
        // suspend inside _plugin.initialize().
        await Future<void>.delayed(const Duration(milliseconds: 30));

        // Dispose while _initialize() is still running (simulating a
        // background worker aborting mid-init).
        var disposeCompleted = false;
        final disposeFuture = service.dispose().then(
          (_) => disposeCompleted = true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(disposeCompleted, isFalse);

        initCompleter.complete();
        await disposeFuture.timeout(const Duration(seconds: 2));
        expect(disposeCompleted, isTrue);

        // After closing Hive boxes (like callbackDispatcher finally), no
        // lingering initialization work re-opens notificationIdsBox.
        await Hive.close();
        await pumpEventQueue();
        expect(
          Hive.isBoxOpen(PlatformNotificationService.notificationIdsBoxName),
          isFalse,
        );
      },
    );

    test(
      'dynamically resolves reopened notificationIdsBox after box recovery',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('notif_reopen');
        addTearDown(() async {
          await Hive.close();
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        });
        Hive.init(tempDir.path);
        final initialBox = await Hive.openBox<dynamic>(
          PlatformNotificationService.notificationIdsBoxName,
        );

        final now = DateTime(2026, 8, 10, 8, 0);
        AppClock.setMockTime(now);
        addTearDown(AppClock.reset);

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          notificationIdsBox: initialBox,
        );
        addTearDown(service.dispose);

        // Simulate HiveLocalDataSource closing & reopening notificationIdsBox.
        await initialBox.close();
        final reopenedBox = await Hive.openBox<dynamic>(
          PlatformNotificationService.notificationIdsBoxName,
        );

        final task = TaskSchedule(
          id: 'S-notif-reopen',
          title: 'Reopened Box Task',
          description: '',
          schedules: [
            DailySchedule(
              id: 'R-reopen',
              startDate: const CivilDay(year: 2026, month: 8, day: 10),
              interval: 1,
              startRelativeTime: const RelativeTime(
                dayOffset: 0,
                hour: 9,
                minute: 0,
              ),
              dueRelativeTime: const RelativeTime(
                dayOffset: 0,
                hour: 17,
                minute: 0,
              ),
              notificationRelativeTimes: const [
                RelativeTime(dayOffset: 0, hour: 10, minute: 0),
              ],
            ),
          ],
        );

        await service.scheduleNotifications(task);

        expect(reopenedBox.get('S-notif-reopen'), isNotEmpty);
      },
    );

    test(
      'Phase 2: attaches Done, Snooze 15m, and Running Behind actions plus structured payload',
      () async {
        final now = DateTime(2026, 12, 28, 8, 0);
        AppClock.setMockTime(now);
        addTearDown(AppClock.reset);

        const day = CivilDay(year: 2026, month: 12, day: 28);
        final instance = TaskInstance(
          id: 'I-act-1',
          scheduleId: 'S-act-1',
          ruleId: 'R-act-1',
          title: 'Take Medicine',
          description: 'With breakfast',
          scheduledDate: day,
          startRelativeTime: const RelativeTime(hour: 9, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 10, minute: 0),
        );
        final task = TaskSchedule(
          id: 'S-act-1',
          title: 'Take Medicine',
          description: 'With breakfast',
          schedules: [
            OneOffSchedule(
              id: 'R-act-1',
              date: day,
              startRelativeTime: const RelativeTime(hour: 9, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 10, minute: 0),
              notificationRelativeTimes: const [
                RelativeTime(hour: 9, minute: 0),
              ],
            ),
          ],
        );

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => [instance],
          registerBackgroundCallback: false,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final call = mockPlugin.scheduled.first;
        final details = call['notificationDetails'] as NotificationDetails;
        final actions = details.android?.actions ?? const [];
        expect(
          actions.map((a) => a.id).toList(),
          equals([
            NotificationActionIds.done,
            NotificationActionIds.snooze15m,
            NotificationActionIds.runningBehind,
          ]),
        );
        expect(actions[0].showsUserInterface, isFalse);
        expect(actions[1].showsUserInterface, isFalse);
        expect(actions[2].showsUserInterface, isTrue);

        final parsed = NotificationActionPayload.tryParse(
          call['payload'] as String?,
        );
        expect(parsed, isNotNull);
        expect(parsed!.scheduleId, equals('S-act-1'));
        expect(parsed.instanceId, equals('I-act-1'));
        expect(parsed.title, equals('Take Medicine'));
        expect(parsed.scheduledDate, equals(day));
      },
    );

    test(
      'Phase 2: syncs primary reminder to plannedStartMinute while preserving lead offset',
      () async {
        final now = DateTime(2026, 12, 28, 8, 0);
        AppClock.setMockTime(now);
        addTearDown(AppClock.reset);

        const day = CivilDay(year: 2026, month: 12, day: 28);
        // Rule reminds 15 minutes before startRelativeTime (09:45 for 10:00 start).
        // Planner shifted task to 14:30 -> reminder should fire at 14:15!
        final instance = TaskInstance(
          id: 'I-sync-1',
          scheduleId: 'S-sync-1',
          ruleId: 'R-sync-1',
          title: 'Write Report',
          description: '',
          scheduledDate: day,
          startRelativeTime: const RelativeTime(hour: 10, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
          plannedStartMinute: 14 * 60 + 30,
          plannedEndMinute: 15 * 60 + 30,
        );
        final task = TaskSchedule(
          id: 'S-sync-1',
          title: 'Write Report',
          description: '',
          schedules: [
            OneOffSchedule(
              id: 'R-sync-1',
              date: day,
              startRelativeTime: const RelativeTime(hour: 10, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
              notificationRelativeTimes: const [
                RelativeTime(hour: 9, minute: 45),
              ],
            ),
          ],
        );

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => [instance],
          registerBackgroundCallback: false,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final fireAt =
            mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime;
        expect(fireAt.hour, equals(14));
        expect(fireAt.minute, equals(15));
      },
    );

    test(
      'Phase 2: snoozeTaskNotification schedules +15m alarm and cancels cleanly with task',
      () async {
        final now = DateTime(2026, 12, 28, 10, 0);
        AppClock.setMockTime(now);
        addTearDown(AppClock.reset);

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          registerBackgroundCallback: false,
        );
        addTearDown(service.dispose);

        await service.snoozeTaskNotification(
          scheduleId: 'S-snooze',
          instanceId: 'I-snooze',
          title: 'Call Plumber',
          delay: const Duration(minutes: 15),
        );

        expect(mockPlugin.scheduled, hasLength(1));
        final call = mockPlugin.scheduled.first;
        final fireAt = call['scheduledDate'] as tz.TZDateTime;
        expect(fireAt.hour, equals(10));
        expect(fireAt.minute, equals(15));
        final snoozeId = call['id'] as int;

        await service.cancelNotifications('S-snooze');
        expect(mockPlugin.cancelled, contains(snoozeId));
      },
    );

    test(
      'Phase 2: getLaunchNotificationResponse returns response when launched via notification',
      () async {
        mockPlugin.launchDetails = const NotificationAppLaunchDetails(
          true,
          notificationResponse: NotificationResponse(
            notificationResponseType:
                NotificationResponseType.selectedNotificationAction,
            actionId: NotificationActionIds.runningBehind,
            payload: '{"scheduleId":"S-1","title":"Laundry"}',
          ),
        );
        final service = PlatformNotificationService(
          plugin: mockPlugin,
          registerBackgroundCallback: false,
        );
        addTearDown(service.dispose);

        final launch = await service.getLaunchNotificationResponse();
        expect(launch, isNotNull);
        expect(launch!.actionId, equals(NotificationActionIds.runningBehind));

        // M3: Subsequent calls return null once consumed.
        final secondRead = await service.getLaunchNotificationResponse();
        expect(secondRead, isNull);
      },
    );

    test(
      'M1: preserves day-before (dayOffset: -1) reminder while syncing same-day lead reminder at notifIndex > 0 and falling back to plannedDateTime when lead is in the past',
      () async {
        // Now is 14:10 on Dec 28.
        final now = DateTime(2026, 12, 28, 14, 10);
        AppClock.setMockTime(now);
        addTearDown(AppClock.reset);

        const dec29 = CivilDay(year: 2026, month: 12, day: 29);
        // Rule has:
        //  [0] day-before at 18:00 (Dec 28 18:00) -> MUST stay Dec 28 18:00!
        //  [1] 30m lead before 09:00 start (08:30 same day) -> MUST sync to 13:30 for planned 14:00!
        final instTomorrow = TaskInstance(
          id: 'I-m1',
          scheduleId: 'S-m1',
          ruleId: 'R-m1',
          title: 'Dentist Prep',
          description: '',
          scheduledDate: dec29,
          startRelativeTime: const RelativeTime(hour: 9, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
          plannedStartMinute: 14 * 60,
          plannedEndMinute: 15 * 60,
        );
        final taskTomorrow = TaskSchedule(
          id: 'S-m1',
          title: 'Dentist Prep',
          description: '',
          schedules: [
            OneOffSchedule(
              id: 'R-m1',
              date: dec29,
              startRelativeTime: const RelativeTime(hour: 9, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
              notificationRelativeTimes: const [
                RelativeTime(dayOffset: -1, hour: 18, minute: 0),
                RelativeTime(dayOffset: 0, hour: 8, minute: 30),
              ],
            ),
          ],
        );

        final service = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => [instTomorrow],
          registerBackgroundCallback: false,
        );
        addTearDown(service.dispose);

        await service.scheduleNotifications(taskTomorrow);

        expect(mockPlugin.scheduled, hasLength(2));
        final firstFire =
            mockPlugin.scheduled[0]['scheduledDate'] as tz.TZDateTime;
        final secondFire =
            mockPlugin.scheduled[1]['scheduledDate'] as tz.TZDateTime;
        // [0] day-before stays Dec 28 18:00
        expect(firstFire.day, equals(28));
        expect(firstFire.hour, equals(18));
        expect(firstFire.minute, equals(0));
        // [1] same-day 30m lead syncs to Dec 29 13:30 (14:00 - 30m)
        expect(secondFire.day, equals(29));
        expect(secondFire.hour, equals(13));
        expect(secondFire.minute, equals(30));

        // Past-lead-but-future-planned fallback:
        // Now is 14:10; planned is 14:20 today; lead is 30m (13:50 is in past) -> falls back to 14:20!
        mockPlugin.scheduled.clear();
        const dec28 = CivilDay(year: 2026, month: 12, day: 28);
        final instSoon = TaskInstance(
          id: 'I-m1-soon',
          scheduleId: 'S-m1-soon',
          ruleId: 'R-m1-soon',
          title: 'Quick Call',
          description: '',
          scheduledDate: dec28,
          startRelativeTime: const RelativeTime(hour: 10, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
          plannedStartMinute: 14 * 60 + 20,
          plannedEndMinute: 14 * 60 + 50,
        );
        final taskSoon = TaskSchedule(
          id: 'S-m1-soon',
          title: 'Quick Call',
          description: '',
          schedules: [
            OneOffSchedule(
              id: 'R-m1-soon',
              date: dec28,
              startRelativeTime: const RelativeTime(hour: 10, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
              notificationRelativeTimes: const [
                RelativeTime(dayOffset: 0, hour: 9, minute: 30),
              ],
            ),
          ],
        );
        final service2 = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => [instSoon],
          registerBackgroundCallback: false,
        );
        addTearDown(service2.dispose);
        await service2.scheduleNotifications(taskSoon);
        expect(mockPlugin.scheduled, hasLength(1));
        final fallbackFire =
            mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime;
        expect(fallbackFire.hour, equals(14));
        expect(fallbackFire.minute, equals(20));
      },
    );

    test(
      'M2: punted originalScheduledDate prevents ghost reminder and multi-instance same-day picks earliest future alarm',
      () async {
        final now = DateTime(2026, 12, 28, 7, 0);
        AppClock.setMockTime(now);
        addTearDown(AppClock.reset);

        const mon = CivilDay(year: 2026, month: 12, day: 28);
        const tue = CivilDay(year: 2026, month: 12, day: 29);

        final rule = DailySchedule(
          id: 'R-daily-m2',
          startDate: mon,
          interval: 1,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          notificationRelativeTimes: const [RelativeTime(hour: 9, minute: 0)],
        );
        final task = TaskSchedule(
          id: 'S-daily-m2',
          title: 'Daily Walk',
          description: '',
          schedules: [rule],
        );

        // Monday occurrence was punted to Tuesday and completed on Monday morning!
        final completedPunted = TaskInstance(
          id: 'I-mon-done',
          scheduleId: task.id,
          ruleId: rule.id,
          title: 'Daily Walk',
          description: '',
          scheduledDate: tue,
          originalScheduledDate: mon,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          status: TaskStatus.completed,
        );

        final service1 = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => [completedPunted],
          registerBackgroundCallback: false,
        );
        addTearDown(service1.dispose);
        await service1.scheduleNotifications(task);

        // Neither Monday (originalScheduledDate) nor Tuesday (scheduledDate) should fire!
        // Next reminder must jump to Wednesday Dec 30!
        expect(mockPlugin.scheduled, hasLength(1));
        final nextDate =
            mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime;
        expect(nextDate.day, equals(30));

        // Same-day multi-instance tie-breaking: later instance listed first must still pick earlier alarm!
        mockPlugin.scheduled.clear();
        final laterInst = TaskInstance(
          id: 'I-later',
          scheduleId: task.id,
          ruleId: rule.id,
          title: 'Daily Walk',
          description: '',
          scheduledDate: tue,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          plannedStartMinute: 17 * 60,
          plannedEndMinute: 17 * 60 + 30,
        );
        final earlierInst = TaskInstance(
          id: 'I-earlier',
          scheduleId: task.id,
          ruleId: rule.id,
          title: 'Daily Walk',
          description: '',
          scheduledDate: tue,
          originalScheduledDate: mon,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          plannedStartMinute: 8 * 60,
          plannedEndMinute: 8 * 60 + 30,
        );

        final service2 = PlatformNotificationService(
          plugin: mockPlugin,
          instancesLookup: (_) => [laterInst, earlierInst],
          registerBackgroundCallback: false,
        );
        addTearDown(service2.dispose);
        await service2.scheduleNotifications(task);

        expect(mockPlugin.scheduled, hasLength(1));
        final chosenFire =
            mockPlugin.scheduled.first['scheduledDate'] as tz.TZDateTime;
        expect(chosenFire.day, equals(29));
        expect(chosenFire.hour, equals(8));
        final chosenPayload = NotificationActionPayload.tryParse(
          mockPlugin.scheduled.first['payload'] as String?,
        );
        expect(chosenPayload?.instanceId, equals('I-earlier'));
      },
    );
  });
}
