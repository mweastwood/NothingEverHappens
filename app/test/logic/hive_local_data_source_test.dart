import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:nothing_ever_happens/logic/hive_local_data_source.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';
import 'package:nothing_ever_happens/logic/error_handler.dart';
import 'package:nothing_ever_happens/logic/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HiveLocalDataSource dataSource;
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('hive_test');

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

    dataSource = HiveLocalDataSource();
    await dataSource.init();
  });

  tearDown(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('Test CRUD operations on tasksBox', () async {
    final task = TaskSchedule(
      id: 'S-task1',
      title: 'Task 1',
      description: 'Desc 1',
      schedules: [],
      activeOccurrenceIndex: 0,
      updatedAt: DateTime.now(),
    );

    await dataSource.saveTask(task);

    final tasks = dataSource.getTasks();
    expect(tasks.length, 1);
    expect(tasks.first.id, 'S-task1');
    expect(tasks.first.title, 'Task 1');

    await dataSource.deleteTask('S-task1');
    final afterDelete = dataSource.getTasks();
    expect(afterDelete.isEmpty, true);
  });

  test('persists and deserializes TaskSchedule appLaunchUrl properly', () async {
    final rawMap = {
      'id': 'S-task-url',
      'title': 'Duolingo Daily',
      'description': 'Practice languages',
      'appLaunchUrl': 'duolingo://app',
      'schedules': <dynamic>[],
      'updatedAt': DateTime.now().toIso8601String(),
    };

    final deserialized = dataSource.taskScheduleFromJson(rawMap);
    expect(deserialized.id, 'S-task-url');
    expect(deserialized.appLaunchUrl, 'duolingo://app');

    final taskWithUrl = TaskSchedule(
      id: 'S-task-url',
      title: 'Duolingo Daily',
      description: 'Practice languages',
      appLaunchUrl: 'duolingo://app',
      schedules: [],
      updatedAt: DateTime.now(),
    );

    await dataSource.saveTask(taskWithUrl);

    // Reinitialize a secondary dataSource instance to load from the persisted box and exercise _taskScheduleFromJson
    final secondDataSource = HiveLocalDataSource();
    await secondDataSource.init();
    final tasks = secondDataSource.getTasks();
    final retrieved = tasks.firstWhere((t) => t.id == 'S-task-url');
    expect(retrieved.appLaunchUrl, 'duolingo://app');
    await secondDataSource.dispose();
  });

  test('Test CRUD operations on instancesBox', () async {
    final instance = TaskInstance(
      id: 'I-inst1',
      scheduleId: 'S-task1',
      ruleId: 'rule1',
      title: 'Inst 1',
      description: 'Desc 1',
      scheduledDate: CivilDay(year: 2026, month: 8, day: 4),
      startRelativeTime: const RelativeTime(dayOffset: 0, hour: 9, minute: 0),
      dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 17, minute: 0),
      updatedAt: DateTime.now(),
    );

    await dataSource.saveInstance(instance);

    final instances = dataSource.getInstances();
    expect(instances.length, 1);
    expect(instances.first.id, 'I-inst1');

    await dataSource.deleteInstance('I-inst1');
    final afterDelete = dataSource.getInstances();
    expect(afterDelete.isEmpty, true);
  });

  test(
    'persists and deserializes TaskSchedule and TaskInstance labelIds properly',
    () async {
      final rawTaskMap = {
        'id': 'S-task-labels',
        'title': 'Task with Labels',
        'description': 'Description',
        'labelIds': ['L-work', 'L-urgent'],
        'schedules': <dynamic>[],
        'updatedAt': DateTime.now().toIso8601String(),
      };
      final deserializedTask = dataSource.taskScheduleFromJson(rawTaskMap);
      expect(deserializedTask.id, 'S-task-labels');
      expect(deserializedTask.labelIds, equals(['L-work', 'L-urgent']));

      final rawInstanceMap = {
        'id': 'I-inst-labels',
        'scheduleId': 'S-task-labels',
        'ruleId': 'R-1',
        'title': 'Instance with Labels',
        'labelIds': ['L-work', 'L-urgent'],
        'scheduledDate': {'year': 2026, 'month': 9, 'day': 16},
        'updatedAt': DateTime.now().toIso8601String(),
      };
      final deserializedInstance = dataSource.taskInstanceFromJson(
        rawInstanceMap,
      );
      expect(deserializedInstance.id, 'I-inst-labels');
      expect(deserializedInstance.labelIds, equals(['L-work', 'L-urgent']));

      final task = TaskSchedule(
        id: 'S-task-labels',
        title: 'Task with Labels',
        description: 'Description',
        labelIds: const ['L-work', 'L-urgent'],
        schedules: [],
        updatedAt: DateTime.now(),
      );
      final instance = TaskInstance(
        id: 'I-inst-labels',
        scheduleId: 'S-task-labels',
        ruleId: 'R-1',
        title: 'Instance with Labels',
        description: 'Instance description',
        labelIds: const ['L-work', 'L-urgent'],
        scheduledDate: const CivilDay(year: 2026, month: 9, day: 16),
        startRelativeTime: const RelativeTime(dayOffset: 0, hour: 9, minute: 0),
        dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 17, minute: 0),
        updatedAt: DateTime.now(),
      );

      await dataSource.saveTask(task);
      await dataSource.saveInstance(instance);

      // Reinitialize a secondary dataSource instance to load from persisted box storage
      final secondDataSource = HiveLocalDataSource();
      await secondDataSource.init();

      final reloadedTask = secondDataSource.getTasks().firstWhere(
        (t) => t.id == 'S-task-labels',
      );
      expect(reloadedTask.labelIds, equals(['L-work', 'L-urgent']));

      final reloadedInstance = secondDataSource.getInstances().firstWhere(
        (i) => i.id == 'I-inst-labels',
      );
      expect(reloadedInstance.labelIds, equals(['L-work', 'L-urgent']));

      await secondDataSource.dispose();
    },
  );

  test('Test stream emissions from watchTasks() and watchInstances()', () async {
    final task = TaskSchedule(
      id: 'S-task2',
      title: 'Task 2',
      description: 'Desc 2',
      schedules: [],
      updatedAt: DateTime.now(),
    );
    final instance = TaskInstance(
      id: 'I-inst2',
      scheduleId: 'S-task2',
      ruleId: 'rule1',
      title: 'Inst 2',
      description: 'Desc 2',
      scheduledDate: CivilDay(year: 2026, month: 8, day: 4),
      startRelativeTime: const RelativeTime(dayOffset: 0, hour: 9, minute: 0),
      dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 17, minute: 0),
      updatedAt: DateTime.now(),
    );

    bool taskEmitted = false;
    bool instanceEmitted = false;

    final tSub = dataSource.watchTasks().listen((tasks) {
      if (tasks.any((t) => t.id == 'S-task2')) taskEmitted = true;
    });
    final iSub = dataSource.watchInstances().listen((instances) {
      if (instances.any((i) => i.id == 'I-inst2')) instanceEmitted = true;
    });

    await dataSource.saveTask(task);
    await dataSource.saveInstance(instance);

    await pumpEventQueue();

    expect(taskEmitted, true);

    // Check if it's in the box directly
    final directInstances = dataSource.getInstances();
    expect(
      directInstances.any((i) => i.id == 'I-inst2'),
      true,
      reason:
          'Instance not found in box directly. Instances: ${directInstances.map((i) => i.id).toList()}',
    );

    expect(instanceEmitted, true, reason: 'Stream did not emit instance');

    await tSub.cancel();
    await iSub.cancel();
  });

  test('Test dirty tracking', () async {
    await dataSource.markDirty('task3');
    final dirtyList1 = dataSource.getDirtyTaskIds();
    expect(dirtyList1, contains('task3'));

    await dataSource.markDirty('inst3');
    final dirtyList2 = dataSource.getDirtyTaskIds();
    expect(dirtyList2, contains('task3'));
    expect(dirtyList2, contains('inst3'));

    await dataSource.clearDirty('task3');
    final dirtyList3 = dataSource.getDirtyTaskIds();
    expect(dirtyList3, isNot(contains('task3')));
    expect(dirtyList3, contains('inst3'));
  });

  test(
    'Test taskScheduleFromJson handles non-boolean preferredBy values safely',
    () async {
      final rawTaskMap = {
        'id': 'task-non-bool',
        'title': 'Non-bool preferredBy Task',
        'description': 'Testing type safety',
        'schedules': <dynamic>[],
        'preferredBy': {
          'user1': true,
          'user2': false,
          'user3': null,
          'user4': 'invalid',
          'user5': 123,
        },
        'updatedAt': DateTime.now().toIso8601String(),
      };

      final task = dataSource.taskScheduleFromJson(rawTaskMap);
      expect(task.id, 'S-task-non-bool');
      expect(task.preferredBy['user1'], true);
      expect(task.preferredBy['user2'], false);
      expect(task.preferredBy['user3'], false);
      expect(task.preferredBy['user4'], false);
      expect(task.preferredBy['user5'], false);
    },
  );

  test('HiveLocalDataSource reports parsing errors to ErrorHandler', () async {
    final errorHandler = ErrorHandler();
    final customDataSource = HiveLocalDataSource(errorHandler: errorHandler);
    await customDataSource.init();

    // 1. Corrupt settings in settingsBox
    final settingsBox = Hive.box<Map>('settingsBox');
    await settingsBox.put('agile', {'hoursAvailable': 'invalid_double'});
    final settings = customDataSource.getSettings();
    expect(settings.hoursAvailable, 8.0);
    expect(errorHandler.history.isNotEmpty, true);

    // 2. Corrupt task in tasksBox
    final tasksBox = Hive.box<Map>('tasksBox');
    await tasksBox.put('corrupt-task', {'id': 123, 'schedules': 'invalid'});
    final tasks = customDataSource.getTasks();
    expect(tasks.isEmpty, true);
    expect(errorHandler.history.length >= 2, true);

    // 3. Corrupt instance in instancesBox
    final instancesBox = Hive.box<Map>('instancesBox');
    await instancesBox.put('corrupt-inst', {
      'id': 456,
      'scheduledDate': 'invalid',
    });
    final instances = customDataSource.getInstances();
    expect(instances.isEmpty, true);
    expect(errorHandler.history.length >= 3, true);
  });

  test(
    'clearAllTasksAndInstances, clearAllDirty, and resetAllData work correctly',
    () async {
      final task = TaskSchedule(
        id: 'S-clear-test',
        title: 'Clear Test',
        description: 'Desc',
        schedules: [],
        updatedAt: DateTime.now(),
      );
      final instance = TaskInstance(
        id: 'I-clear-test',
        scheduleId: 'S-clear-test',
        ruleId: 'rule1',
        title: 'Clear Inst',
        description: 'Desc',
        scheduledDate: CivilDay(year: 2026, month: 8, day: 15),
        startRelativeTime: const RelativeTime(dayOffset: 0, hour: 9, minute: 0),
        dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 17, minute: 0),
        updatedAt: DateTime.now(),
      );

      await dataSource.saveTask(task);
      await dataSource.saveInstance(instance);
      await dataSource.markDirty('S-clear-test');
      await dataSource.setMigrationCompleted(true);

      expect(dataSource.getTasks().length, 1);
      expect(dataSource.getInstances().length, 1);
      expect(dataSource.getDirtyTaskIds().length, 1);
      expect(dataSource.isMigrationCompleted(), true);

      await dataSource.clearAllTasksAndInstances();
      expect(dataSource.getTasks().isEmpty, true);
      expect(dataSource.getInstances().isEmpty, true);
      expect(dataSource.getDirtyTaskIds().length, 1);

      await dataSource.clearAllDirty();
      expect(dataSource.getDirtyTaskIds().isEmpty, true);

      await dataSource.saveTask(task);
      await dataSource.markDirty('S-clear-test');
      await dataSource.setActiveUserId('user-abc');
      await dataSource.saveSettings(const UserSettings(hoursAvailable: 4.5));
      expect(dataSource.getTasks().length, 1);
      expect(dataSource.getActiveUserId(), 'user-abc');
      expect(dataSource.getSettings().hoursAvailable, 4.5);

      await dataSource.resetAllData();
      expect(dataSource.getTasks().isEmpty, true);
      expect(dataSource.getInstances().isEmpty, true);
      expect(dataSource.getDirtyTaskIds().isEmpty, true);
      expect(dataSource.isMigrationCompleted(), false);
      expect(dataSource.getActiveUserId(), isNull);
      expect(dataSource.getSettings().hoursAvailable, 8.0);
    },
  );

  test(
    'getActiveUserId and setActiveUserId persist and clear correctly',
    () async {
      expect(dataSource.getActiveUserId(), isNull);

      await dataSource.setActiveUserId('user-123');
      expect(dataSource.getActiveUserId(), 'user-123');

      await dataSource.setActiveUserId('user-456');
      expect(dataSource.getActiveUserId(), 'user-456');

      await dataSource.setActiveUserId(null);
      expect(dataSource.getActiveUserId(), isNull);
    },
  );

  test('watchMigrationCompleted emits reactive updates', () async {
    final emissions = <bool>[];
    final sub = dataSource.watchMigrationCompleted().listen(emissions.add);

    await dataSource.setMigrationCompleted(true);
    await dataSource.setMigrationCompleted(false);
    await dataSource.setMigrationCompleted(true);

    await pumpEventQueue();

    expect(emissions, containsAllInOrder([false, true, false, true]));
    await sub.cancel();
  });

  test('dispose closes all streams and stream controllers', () async {
    bool tasksDone = false;
    bool instancesDone = false;
    bool settingsDone = false;
    bool migrationDone = false;

    dataSource.watchTasks().listen(null, onDone: () => tasksDone = true);
    dataSource.watchInstances().listen(
      null,
      onDone: () => instancesDone = true,
    );
    dataSource.watchSettings().listen(null, onDone: () => settingsDone = true);
    dataSource.watchMigrationCompleted().listen(
      null,
      onDone: () => migrationDone = true,
    );

    await dataSource.dispose();
    await pumpEventQueue();

    expect(tasksDone, isTrue);
    expect(instancesDone, isTrue);
    expect(settingsDone, isTrue);
    expect(migrationDone, isTrue);
  });

  test(
    'init() concurrently opens all 5 boxes and initializes state cleanly',
    () async {
      final customDataSource = HiveLocalDataSource();
      await customDataSource.init();

      expect(customDataSource.isFallbackInMemoryMode, isFalse);
      expect(Hive.isBoxOpen('tasksBox'), isTrue);
      expect(Hive.isBoxOpen('instancesBox'), isTrue);
      expect(Hive.isBoxOpen('syncMetaBox'), isTrue);
      expect(Hive.isBoxOpen('settingsBox'), isTrue);
      expect(Hive.isBoxOpen('recipesBox'), isTrue);

      await customDataSource.dispose();
    },
  );

  test(
    'Batch operations saveInstances, deleteInstances, markDirtyBatch, clearDirtyBatch work efficiently',
    () async {
      final instances = List.generate(
        100,
        (i) => TaskInstance(
          id: 'I-batch-$i',
          scheduleId: 'S-batch',
          ruleId: 'rule1',
          title: 'Batch Inst $i',
          description: 'Desc',
          scheduledDate: CivilDay(year: 2026, month: 8, day: 19),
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
          updatedAt: DateTime.now(),
        ),
      );

      // Save batch
      await dataSource.saveInstances(instances);
      expect(dataSource.getInstances().length, 100);

      // Mark dirty batch
      final dirtyIds = instances.map((i) => i.id).toList();
      await dataSource.markDirtyBatch(dirtyIds);
      expect(dataSource.getDirtyTaskIds().length, 100);

      // Clear dirty batch
      await dataSource.clearDirtyBatch(dirtyIds.sublist(0, 50));
      expect(dataSource.getDirtyTaskIds().length, 50);

      // Delete instances batch
      final deleteIds = instances.sublist(0, 50).map((i) => i.id).toList();
      await dataSource.deleteInstances(deleteIds);
      expect(dataSource.getInstances().length, 50);
    },
  );

  test('cancels box watch subscriptions on dispose', () async {
    final tasksEvents = <List<TaskSchedule>>[];
    final instancesEvents = <List<TaskInstance>>[];
    bool tasksDone = false;
    bool instancesDone = false;

    dataSource.watchTasks().listen(
      tasksEvents.add,
      onDone: () => tasksDone = true,
    );
    dataSource.watchInstances().listen(
      instancesEvents.add,
      onDone: () => instancesDone = true,
    );

    await dataSource.dispose();
    await pumpEventQueue();

    expect(tasksDone, isTrue);
    expect(instancesDone, isTrue);

    final tasksCountPostDispose = tasksEvents.length;
    final instancesCountPostDispose = instancesEvents.length;

    final tasksBox = await Hive.openBox<Map>('tasksBox');
    await tasksBox.put('S-post-dispose', {
      'id': 'S-post-dispose',
      'title': 'Post dispose task',
      'description': 'Desc',
      'schedules': <dynamic>[],
      'updatedAt': DateTime.now().toIso8601String(),
    });

    final instancesBox = await Hive.openBox<Map>('instancesBox');
    await instancesBox.put('I-post-dispose', {
      'id': 'I-post-dispose',
      'taskId': 'S-post-dispose',
      'civilDay': 20260826,
      'due': DateTime.now().toIso8601String(),
      'status': 'pending',
      'updatedAt': DateTime.now().toIso8601String(),
    });

    final recipesBox = await Hive.openBox<Map>('recipesBox');
    await recipesBox.put('R-post-dispose', {
      'id': 'R-post-dispose',
      'title': 'Post dispose recipe',
      'servings': 2,
      'ingredients': <dynamic>[],
      'steps': <dynamic>[],
      'updatedAt': DateTime.now().toIso8601String(),
    });

    final settingsBox = await Hive.openBox<Map>('settingsBox');
    await settingsBox.put('agile', {
      'workingHoursStart': 9,
      'workingHoursEnd': 17,
    });

    final syncMetaBox = await Hive.openBox<Map>('syncMetaBox');
    await syncMetaBox.put('dirty_tasks', {
      'list': ['S-post-dispose'],
    });

    await pumpEventQueue();

    expect(tasksEvents.length, equals(tasksCountPostDispose));
    expect(instancesEvents.length, equals(instancesCountPostDispose));
  });

  test(
    'HiveLocalDataSource logs errors to AppLogger when logger is provided',
    () async {
      final logger = AppLogger();
      final customDataSource = HiveLocalDataSource(logger: logger);
      await customDataSource.init();

      final settingsBox = Hive.box<Map>('settingsBox');
      await settingsBox.put('agile', {'hoursAvailable': 'invalid_double'});
      await pumpEventQueue();
      final settings = customDataSource.getSettings();
      expect(settings.hoursAvailable, 8.0);

      final errorEvents = logger
          .getEvents()
          .where((e) => e.level == LogLevel.error)
          .toList();
      expect(errorEvents.isNotEmpty, true);
      expect(
        errorEvents.any(
          (e) => e.category == 'hive' && e.message.contains('parse settings'),
        ),
        true,
      );
    },
  );

  test(
    'Hive UTC round-trip (toUtc() on write and read) preserves updatedAt and completedAt',
    () async {
      final localNow = DateTime(2026, 9, 16, 15, 30, 45, 123);
      final completedTime = DateTime(2026, 9, 16, 16, 0, 0, 456);

      final task = TaskSchedule(
        id: 'S-utc-test',
        title: 'UTC Task',
        description: 'Test UTC round-trip',
        schedules: [],
        updatedAt: localNow,
      );
      await dataSource.saveTask(task);

      final instance = TaskInstance(
        id: 'I-utc-test',
        scheduleId: 'S-utc-test',
        ruleId: 'R-1',
        title: 'UTC Instance',
        description: 'UTC Instance Description',
        scheduledDate: const CivilDay(year: 2026, month: 9, day: 16),
        startRelativeTime: const RelativeTime(dayOffset: 0, hour: 9, minute: 0),
        dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 17, minute: 0),
        status: TaskStatus.completed,
        completedAt: completedTime,
        updatedAt: localNow,
      );
      await dataSource.saveInstance(instance);

      final savedTask = dataSource.getTasks().firstWhere(
        (t) => t.id == 'S-utc-test',
      );
      expect(savedTask.updatedAt.isUtc, isTrue);
      expect(
        savedTask.updatedAt.millisecondsSinceEpoch,
        equals(localNow.millisecondsSinceEpoch),
      );

      final savedInst = dataSource.getInstances().firstWhere(
        (i) => i.id == 'I-utc-test',
      );
      expect(savedInst.updatedAt.isUtc, isTrue);
      expect(
        savedInst.updatedAt.millisecondsSinceEpoch,
        equals(localNow.millisecondsSinceEpoch),
      );
      expect(savedInst.completedAt!.isUtc, isTrue);
      expect(
        savedInst.completedAt!.millisecondsSinceEpoch,
        equals(completedTime.millisecondsSinceEpoch),
      );

      final rawTaskMap = Hive.box<Map>('tasksBox').get('S-utc-test');
      expect(rawTaskMap!['updatedAt'], endsWith('Z'));
      expect(
        rawTaskMap['updatedAt'],
        equals(localNow.toUtc().toIso8601String()),
      );

      final rawInstMap = Hive.box<Map>('instancesBox').get('I-utc-test');
      expect(rawInstMap!['updatedAt'], endsWith('Z'));
      expect(
        rawInstMap['updatedAt'],
        equals(localNow.toUtc().toIso8601String()),
      );
      expect(rawInstMap['completedAt'], endsWith('Z'));
      expect(
        rawInstMap['completedAt'],
        equals(completedTime.toUtc().toIso8601String()),
      );

      final reloadedDataSource = HiveLocalDataSource();
      await reloadedDataSource.init();

      final reloadedTask = reloadedDataSource.getTasks().firstWhere(
        (t) => t.id == 'S-utc-test',
      );
      expect(reloadedTask.updatedAt.isUtc, isTrue);
      expect(
        reloadedTask.updatedAt.millisecondsSinceEpoch,
        equals(localNow.millisecondsSinceEpoch),
      );

      final reloadedInst = reloadedDataSource.getInstances().firstWhere(
        (i) => i.id == 'I-utc-test',
      );
      expect(reloadedInst.updatedAt.isUtc, isTrue);
      expect(
        reloadedInst.updatedAt.millisecondsSinceEpoch,
        equals(localNow.millisecondsSinceEpoch),
      );
      expect(reloadedInst.completedAt!.isUtc, isTrue);
      expect(
        reloadedInst.completedAt!.millisecondsSinceEpoch,
        equals(completedTime.millisecondsSinceEpoch),
      );

      await reloadedDataSource.dispose();
    },
  );

  test(
    'appLaunchCount, tasksCompletedCount, and exportRawState persist and export accurately',
    () async {
      expect(dataSource.getAppLaunchCount(), 0);
      expect(await dataSource.incrementAppLaunchCount(), 1);
      expect(await dataSource.incrementAppLaunchCount(), 2);
      expect(dataSource.getAppLaunchCount(), 2);

      expect(dataSource.getTasksCompletedCount(), 0);
      expect(await dataSource.incrementTasksCompletedCount(), 1);
      expect(dataSource.getTasksCompletedCount(), 1);

      final task = TaskSchedule(
        id: 'S-export-1',
        title: 'Export Task',
        description: 'Desc',
        schedules: const [],
        updatedAt: DateTime.utc(2026, 9, 16, 12, 0),
      );
      await dataSource.saveTask(task);
      await dataSource.markDirty('S-export-1');

      final rawState = dataSource.exportRawState();
      expect(rawState['inMemoryFallback'], isFalse);
      expect((rawState['tasks'] as List).length, 1);
      expect(
        (rawState['syncMeta'] as Map<String, dynamic>)['dirty_tasks'],
        contains('S-export-1'),
      );
    },
  );

  test(
    'persists and retrieves appEnvironment and isActivePremium across restarts',
    () async {
      expect(dataSource.getAppEnvironment(), isNull);
      expect(dataSource.getIsActivePremium(), isNull);

      await dataSource.setAppEnvironment('prod');
      await dataSource.setIsActivePremium(true);

      expect(dataSource.getAppEnvironment(), 'prod');
      expect(dataSource.getIsActivePremium(), isTrue);

      final reloadedDataSource = HiveLocalDataSource();
      await reloadedDataSource.init();

      expect(reloadedDataSource.getAppEnvironment(), 'prod');
      expect(reloadedDataSource.getIsActivePremium(), isTrue);

      await reloadedDataSource.setIsActivePremium(false);
      expect(reloadedDataSource.getIsActivePremium(), isFalse);

      await reloadedDataSource.resetAllData();
      expect(reloadedDataSource.getIsActivePremium(), isNull);
      expect(reloadedDataSource.getAppEnvironment(), 'prod');

      await reloadedDataSource.dispose();
    },
  );

  test(
    'recovers automatically when syncMetaBox throws FileSystemException: File closed',
    () async {
      final errorHandler = ErrorHandler();
      final ds = HiveLocalDataSource(errorHandler: errorHandler);
      await ds.init();

      // Simulate a StorageBackendVm whose underlying RandomAccessFile was
      // closed mid-compaction while Box.isOpen still reports true.
      final brokenBox = _ClosedFileFakeBox(
        '/data/user/0/com.mweastwood.nothing_ever_happens/app_flutter/syncmetabox.hive',
      );
      ds.setSyncMetaBoxForTesting(brokenBox);

      // Should not throw; should report non-fatally, reopen syncMetaBox, and
      // persist both values cleanly on retry.
      await ds.setIsActivePremium(true);
      await ds.markDirty('S-recovered-1');

      expect(brokenBox.closeCalled, isTrue);
      expect(errorHandler.history, isNotEmpty);
      expect(errorHandler.history.first.error, isA<FileSystemException>());
      expect(ds.getIsActivePremium(), isTrue);
      expect(ds.getDirtyTaskIds(), contains('S-recovered-1'));

      // Verify data actually persisted to the reopened on-disk Hive box.
      final boxOnDisk = Hive.box<Map>('syncMetaBox');
      expect(boxOnDisk.get('is_active_premium'), equals({'value': true}));
      expect(
        (boxOnDisk.get('dirty_tasks')?['list'] as List?),
        contains('S-recovered-1'),
      );

      await ds.dispose();
    },
  );

  test(
    'degrades gracefully to in-memory _memMeta when syncMetaBox reopen also fails',
    () async {
      final errorHandler = ErrorHandler();
      final ds = HiveLocalDataSource(errorHandler: errorHandler);
      await ds.init();

      const fakePath =
          '/data/user/0/com.mweastwood.nothing_ever_happens/app_flutter/syncmetabox.hive';
      ds.setSyncMetaBoxForTesting(_ClosedFileFakeBox(fakePath));
      ds.boxOpenerOverride = (_) async =>
          throw const FileSystemException('File closed', fakePath);

      await ds.setIsActivePremium(true);
      await ds.markDirty('S-mem-only');
      final launchCount = await ds.incrementAppLaunchCount();

      expect(errorHandler.history, isNotEmpty);
      expect(ds.getIsActivePremium(), isTrue);
      expect(ds.getDirtyTaskIds(), contains('S-mem-only'));
      expect(launchCount, equals(1));
      expect(ds.getAppLaunchCount(), equals(1));

      await ds.dispose();
    },
  );

  test(
    'serializes concurrent syncMetaBox writes without losing counter or dirty-list updates',
    () async {
      await Future.wait([
        for (int i = 0; i < 10; i++) dataSource.incrementAppLaunchCount(),
        for (int i = 0; i < 10; i++) dataSource.markDirty('S-concurrent-$i'),
        dataSource.setIsActivePremium(true),
      ]);

      expect(dataSource.getAppLaunchCount(), equals(10));
      expect(dataSource.getIsActivePremium(), isTrue);
      final dirty = dataSource.getDirtyTaskIds();
      expect(dirty.length, equals(10));
      for (int i = 0; i < 10; i++) {
        expect(dirty, contains('S-concurrent-$i'));
      }
    },
  );

  test(
    'dispose(closeBoxes: true) closes all Hive boxes cleanly for headless workers',
    () async {
      expect(Hive.isBoxOpen('tasksBox'), isTrue);
      expect(Hive.isBoxOpen('instancesBox'), isTrue);
      expect(Hive.isBoxOpen('syncMetaBox'), isTrue);
      expect(Hive.isBoxOpen('settingsBox'), isTrue);
      expect(Hive.isBoxOpen('recipesBox'), isTrue);
      expect(Hive.isBoxOpen('notificationIdsBox'), isTrue);

      await dataSource.dispose(closeBoxes: true);

      expect(Hive.isBoxOpen('tasksBox'), isFalse);
      expect(Hive.isBoxOpen('instancesBox'), isFalse);
      expect(Hive.isBoxOpen('syncMetaBox'), isFalse);
      expect(Hive.isBoxOpen('settingsBox'), isFalse);
      expect(Hive.isBoxOpen('recipesBox'), isFalse);
      expect(Hive.isBoxOpen('notificationIdsBox'), isFalse);
    },
  );

  test(
    're-hydrates full in-memory syncMetaBox and tasksBox snapshots when recovery recreates corrupted boxes clean on disk',
    () async {
      final errorHandler = ErrorHandler();
      final ds = HiveLocalDataSource(errorHandler: errorHandler);
      await ds.init();

      // Seed multiple keys in both syncMetaBox and tasksBox.
      await ds.setAppEnvironment('prod');
      await ds.setActiveUserId('user-42');
      await ds.setMigrationCompleted(true);
      await ds.markDirty('S-preexisting-1');
      await ds.incrementAppLaunchCount();

      final task1 = TaskSchedule(
        id: 'S-preexisting-1',
        title: 'Preexisting Task 1',
        description: 'Must survive clean recreate',
        schedules: const [],
        updatedAt: DateTime.utc(2026, 11, 1, 10, 0),
      );
      final task2 = TaskSchedule(
        id: 'S-preexisting-2',
        title: 'Preexisting Task 2',
        description: 'Must also survive clean recreate',
        schedules: const [],
        updatedAt: DateTime.utc(2026, 11, 1, 11, 0),
      );
      await ds.saveTasks([task1, task2]);

      // Close real boxes on disk, then corrupt the .hive files and inject
      // closed-file fakes so _recoverBox -> _openBoxSafely fails the first
      // real Hive.openBox call, deletes the corrupted box from disk, creates a
      // brand-new empty box, and must re-hydrate the full in-memory snapshot.
      await Hive.box<Map>('syncMetaBox').close();
      await Hive.box<Map>('tasksBox').close();

      await File(
        '${tempDir.path}/syncmetabox.hive',
      ).writeAsBytes(List<int>.filled(64, 0xFF));
      await File(
        '${tempDir.path}/tasksbox.hive',
      ).writeAsBytes(List<int>.filled(64, 0xFF));

      ds.setSyncMetaBoxForTesting(
        _ClosedFileFakeBox('${tempDir.path}/syncmetabox.hive'),
      );
      ds.setTasksBoxForTesting(
        _ClosedFileFakeBox('${tempDir.path}/tasksbox.hive'),
      );

      // Trigger one write on each box.
      await ds.setIsActivePremium(true);
      final task3 = TaskSchedule(
        id: 'S-after-recreate',
        title: 'Task After Recreate',
        description: 'New task',
        schedules: const [],
        updatedAt: DateTime.utc(2026, 11, 1, 12, 0),
      );
      await ds.saveTask(task3);

      // Verify in-memory state preserved every pre-existing key.
      expect(ds.getAppEnvironment(), equals('prod'));
      expect(ds.getActiveUserId(), equals('user-42'));
      expect(ds.isMigrationCompleted(), isTrue);
      expect(ds.getDirtyTaskIds(), contains('S-preexisting-1'));
      expect(ds.getAppLaunchCount(), equals(1));
      expect(ds.getIsActivePremium(), isTrue);
      expect(
        ds.getTasks().map((t) => t.id),
        containsAll(['S-preexisting-1', 'S-preexisting-2', 'S-after-recreate']),
      );

      // Close boxes and reload from disk in a brand-new HiveLocalDataSource to
      // prove re-hydration actually persisted to disk!
      await ds.dispose(closeBoxes: true);
      final reloaded = HiveLocalDataSource();
      await reloaded.init();
      addTearDown(reloaded.dispose);

      expect(reloaded.getAppEnvironment(), equals('prod'));
      expect(reloaded.getActiveUserId(), equals('user-42'));
      expect(reloaded.isMigrationCompleted(), isTrue);
      expect(reloaded.getDirtyTaskIds(), contains('S-preexisting-1'));
      expect(reloaded.getAppLaunchCount(), equals(1));
      expect(reloaded.getIsActivePremium(), isTrue);
      expect(
        reloaded.getTasks().map((t) => t.id),
        containsAll(['S-preexisting-1', 'S-preexisting-2', 'S-after-recreate']),
      );
    },
  );

  test(
    'serializes concurrent tasksBox writes during recovery without dropping writes or duplicating watchers',
    () async {
      final errorHandler = ErrorHandler();
      final ds = HiveLocalDataSource(errorHandler: errorHandler);
      await ds.init();
      addTearDown(ds.dispose);

      // Replace real tasksBox with a failing fake while real tasksBox is closed.
      await Hive.box<Map>('tasksBox').close();
      ds.setTasksBoxForTesting(
        _ClosedFileFakeBox('${tempDir.path}/tasksbox.hive'),
      );

      final tasks = [
        for (var i = 0; i < 4; i++)
          TaskSchedule(
            id: 'S-conc-rec-$i',
            title: 'Concurrent Task $i',
            description: 'Desc',
            schedules: const [],
            updatedAt: DateTime.utc(2026, 11, 2, 10, i),
          ),
      ];

      await Future.wait(tasks.map(ds.saveTask));

      // All 4 tasks must be present both in memory and on disk.
      expect(
        ds.getTasks().map((t) => t.id),
        containsAll([for (var i = 0; i < 4; i++) 'S-conc-rec-$i']),
      );
      final diskTasksBox = Hive.box<Map>('tasksBox');
      for (var i = 0; i < 4; i++) {
        expect(diskTasksBox.containsKey('S-conc-rec-$i'), isTrue);
      }

      // Verify exactly one watcher is attached by counting stream emissions on
      // a single external box put (skipping BehaviorSubject's seeded value).
      var externalEmissions = 0;
      final sub = ds.watchTasks().skip(1).listen((_) => externalEmissions++);
      addTearDown(sub.cancel);

      await diskTasksBox.put('S-external-check', {
        'id': 'S-external-check',
        'title': 'External Check',
        'description': '',
        'schedules': <dynamic>[],
        'updatedAt': DateTime.utc(2026, 11, 2, 12, 0).toIso8601String(),
      });
      await pumpEventQueue();

      expect(externalEmissions, equals(1));
    },
  );

  test(
    'closes reopened box cleanly when retry write also fails so no handle leaks',
    () async {
      final errorHandler = ErrorHandler();
      final ds = HiveLocalDataSource(errorHandler: errorHandler);
      await ds.init();
      addTearDown(ds.dispose);

      final firstBroken = _ClosedFileFakeBox(
        '${tempDir.path}/syncmetabox.hive',
      );
      final secondBroken = _ClosedFileFakeBox(
        '${tempDir.path}/syncmetabox.hive',
      );
      ds.setSyncMetaBoxForTesting(firstBroken);
      ds.boxOpenerOverride = (_) async => secondBroken;

      await ds.setIsActivePremium(true);

      expect(firstBroken.closeCalled, isTrue);
      expect(secondBroken.closeCalled, isTrue);
      expect(ds.getIsActivePremium(), isTrue);
      expect(errorHandler.history.length, greaterThanOrEqualTo(2));
    },
  );

  test(
    'dispose(closeBoxes: true) waits for in-flight recovery and closes newly opened box',
    () async {
      final ds = HiveLocalDataSource();
      await ds.init();

      await Hive.box<Map>('syncMetaBox').close();
      ds.setSyncMetaBoxForTesting(
        _ClosedFileFakeBox('${tempDir.path}/syncmetabox.hive'),
      );

      final openGate = Completer<void>();
      ds.boxOpenerOverride = (boxName) async {
        await openGate.future;
        return Hive.openBox<Map>(boxName);
      };

      final writeFuture = ds.setIsActivePremium(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final disposeFuture = ds.dispose(closeBoxes: true);
      openGate.complete();

      await Future.wait([writeFuture, disposeFuture]);

      expect(Hive.isBoxOpen('syncMetaBox'), isFalse);
      expect(Hive.isBoxOpen('tasksBox'), isFalse);
    },
  );

  test(
    'attachObservability wires ErrorHandler and AppLogger after construction',
    () async {
      final ds = HiveLocalDataSource();
      await ds.init();
      addTearDown(ds.dispose);

      final errorHandler = ErrorHandler();
      final logger = AppLogger();
      ds.attachObservability(errorHandler: errorHandler, logger: logger);

      ds.setSyncMetaBoxForTesting(
        _ClosedFileFakeBox('${tempDir.path}/syncmetabox.hive'),
      );
      await ds.setIsActivePremium(true);

      expect(errorHandler.history, isNotEmpty);
      expect(
        logger.getEvents().any(
          (e) => e.level == LogLevel.error && e.category == 'hive',
        ),
        isTrue,
      );
    },
  );
}

class _ClosedFileFakeBox extends Fake implements Box<Map> {
  final String _path;
  bool _open = true;
  bool closeCalled = false;

  _ClosedFileFakeBox(this._path);

  @override
  bool get isOpen => _open;

  @override
  bool get isEmpty => true;

  @override
  Map? get(dynamic key, {Map? defaultValue}) => defaultValue;

  @override
  Future<void> put(dynamic key, Map value) async {
    throw FileSystemException('File closed', _path);
  }

  @override
  Future<void> putAll(Map<dynamic, Map> entries) async {
    throw FileSystemException('File closed', _path);
  }

  @override
  Future<void> delete(dynamic key) async {
    throw FileSystemException('File closed', _path);
  }

  @override
  Future<void> deleteAll(Iterable<dynamic> keys) async {
    throw FileSystemException('File closed', _path);
  }

  @override
  Future<int> clear() async {
    throw FileSystemException('File closed', _path);
  }

  @override
  Future<void> close() async {
    closeCalled = true;
    _open = false;
    throw FileSystemException('File closed', _path);
  }
}
