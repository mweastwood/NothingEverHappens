import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/recipes/recipe.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';
import 'package:nothing_ever_happens/logic/error_handler.dart';
import 'package:nothing_ever_happens/logic/app_logger.dart';
import 'package:rxdart/rxdart.dart';

final Provider<HiveLocalDataSource> hiveLocalDataSourceProvider =
    Provider<HiveLocalDataSource>((ref) {
      final ds = HiveLocalDataSource(
        errorHandler: ref.read(errorHandlerProvider),
        logger: ref.watch(appLoggerProvider),
      );
      ref.onDispose(() => ds.dispose());
      return ds;
    });

class HiveLocalDataSource {
  static const String _tasksBoxName = 'tasksBox';
  static const String _instancesBoxName = 'instancesBox';
  static const String _syncMetaBoxName = 'syncMetaBox';
  static const String _settingsBoxName = 'settingsBox';
  static const String _recipesBoxName = 'recipesBox';
  static const String _notificationIdsBoxName = 'notificationIdsBox';

  final ErrorHandler? errorHandler;
  final AppLogger? logger;

  Box<Map>? _tasksBox;
  Box<Map>? _instancesBox;
  Box<Map>? _syncMetaBox;
  Box<Map>? _settingsBox;
  Box<Map>? _recipesBox;
  Box<dynamic>? _notificationIdsBox;

  final List<StreamSubscription<BoxEvent>> _boxWatchSubscriptions = [];

  /// Optional test hook to override box opening during recovery tests.
  @visibleForTesting
  Future<Box<dynamic>> Function(String boxName)? boxOpenerOverride;

  HiveLocalDataSource({this.errorHandler, this.logger});

  @visibleForTesting
  void setSyncMetaBoxForTesting(Box<Map>? box) {
    _syncMetaBox = box;
  }

  final Map<String, TaskSchedule> _memTasks = {};
  final Map<String, TaskInstance> _memInstances = {};
  final Map<String, Recipe> _memRecipes = {};
  final Map<String, dynamic> _memMeta = {};
  UserSettings _memSettings = const UserSettings(hoursAvailable: 8.0);
  Map<String, dynamic> _memRawSettings = {};

  final _tasksSubject = BehaviorSubject<List<TaskSchedule>>.seeded(const []);
  final _instancesSubject = BehaviorSubject<List<TaskInstance>>.seeded(
    const [],
  );
  final _recipesSubject = BehaviorSubject<List<Recipe>>.seeded(const []);
  final _settingsSubject = BehaviorSubject<UserSettings>.seeded(
    const UserSettings(hoursAvailable: 8.0),
  );
  final _migrationCompletedSubject = BehaviorSubject<bool>.seeded(false);
  final _dirtyTaskIdsSubject = BehaviorSubject<List<String>>.seeded(const []);

  bool isFallbackInMemoryMode = false;

  int _internalWriteDepth = 0;
  bool get _isWritingInternally => _internalWriteDepth > 0;

  Future<void> _syncMetaWriteQueue = Future<void>.value();

  Future<T> _enqueueSyncMetaWrite<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _syncMetaWriteQueue = _syncMetaWriteQueue.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  void _reportBoxError(
    String boxName,
    String actionLabel,
    Object error,
    StackTrace stackTrace,
  ) {
    errorHandler?.report(error, stackTrace: stackTrace);
    logger?.error(
      'hive',
      'Hive box "$boxName" failed during $actionLabel',
      error: error,
      stackTrace: stackTrace,
    );
  }

  Future<Box<T>> _openBox<T>(String boxName) async {
    final override = boxOpenerOverride;
    if (override != null) {
      return (await override(boxName)) as Box<T>;
    }
    return Hive.openBox<T>(boxName);
  }

  Future<Box<T>?> _openBoxSafely<T>(String boxName) async {
    try {
      return await _openBox<T>(boxName);
    } catch (e, st) {
      errorHandler?.report(e, stackTrace: st);
      logger?.error(
        'hive',
        'Box "$boxName" opening failed on app upgrade. Re-creating clean box.',
        error: e,
        stackTrace: st,
      );
      try {
        await Hive.deleteBoxFromDisk(boxName);
        return await _openBox<T>(boxName);
      } catch (err, stack) {
        errorHandler?.report(err, stackTrace: stack);
        logger?.error(
          'hive',
          'Failed to recreate box "$boxName"',
          error: err,
          stackTrace: stack,
        );
        return null;
      }
    }
  }

  Future<Box<T>?> _recoverBox<T>(
    String boxName,
    Box<T> brokenBox,
    void Function(Box<T>?) setBox,
  ) async {
    setBox(null);
    try {
      if (brokenBox.isOpen) {
        // BoxBaseImpl.close() marks the box closed and unregisters it from Hive
        // before calling backend.close(), so even if closing the underlying
        // RandomAccessFile throws FileSystemException, Hive will open a fresh
        // backend on the subsequent openBox call.
        await brokenBox.close();
      }
    } catch (_) {
      // Ignore close failures on already-closed file handles.
    }

    final reopened = await _openBoxSafely<T>(boxName);
    setBox(reopened);
    if (reopened != null && reopened.isOpen) {
      await _setupBoxWatchers();
    }
    return reopened;
  }

  Future<void> _executeBoxWrite<T>({
    required String boxName,
    required Box<T>? Function() getBox,
    required void Function(Box<T>?) setBox,
    required Future<void> Function(Box<T> box) operation,
    required String actionLabel,
  }) async {
    final box = getBox();
    if (box == null || !box.isOpen) return;
    try {
      await operation(box);
    } catch (e, st) {
      if (e is! FileSystemException && e is! HiveError) {
        rethrow;
      }
      _reportBoxError(boxName, actionLabel, e, st);
      final reopened = await _recoverBox<T>(boxName, box, setBox);
      if (reopened != null && reopened.isOpen) {
        try {
          await operation(reopened);
        } catch (retryErr, retrySt) {
          _reportBoxError(
            boxName,
            '$actionLabel (after reopen)',
            retryErr,
            retrySt,
          );
          setBox(null);
        }
      }
    }
  }

  Future<void> init() async {
    try {
      await Hive.initFlutter();
      final results = await Future.wait([
        _openBoxSafely<Map>(_tasksBoxName),
        _openBoxSafely<Map>(_instancesBoxName),
        _openBoxSafely<Map>(_syncMetaBoxName),
        _openBoxSafely<Map>(_settingsBoxName),
        _openBoxSafely<Map>(_recipesBoxName),
        _openBoxSafely<dynamic>(_notificationIdsBoxName),
      ]);
      _tasksBox = results[0] as Box<Map>?;
      _instancesBox = results[1] as Box<Map>?;
      _syncMetaBox = results[2] as Box<Map>?;
      _settingsBox = results[3] as Box<Map>?;
      _recipesBox = results[4] as Box<Map>?;
      _notificationIdsBox = results[5];
    } catch (e, st) {
      isFallbackInMemoryMode = true;
      errorHandler?.report(e, stackTrace: st);
      logger?.error(
        'hive',
        'Hive storage failed to initialize. Falling back to in-memory mode',
        error: e,
        stackTrace: st,
      );
    }

    _loadFromBoxes();

    _emitTasks();
    _emitInstances();
    _emitRecipes();
    _emitSettings();
    _emitSyncMeta();

    await _setupBoxWatchers();
  }

  void _loadEntityBox<T>({
    required Box<Map>? box,
    required Map<String, T> targetMap,
    required T Function(Map<String, dynamic>) fromJson,
    required String Function(T) idOf,
    required String entityName,
  }) {
    targetMap.clear();
    if (box == null || !box.isOpen) return;
    for (final map in box.values) {
      try {
        final data = Map<String, dynamic>.from(map);
        final entity = fromJson(data);
        targetMap[idOf(entity)] = entity;
      } catch (e, st) {
        errorHandler?.report(e, stackTrace: st);
        logger?.error(
          'hive',
          'Failed to parse $entityName from Hive',
          error: e,
          stackTrace: st,
        );
      }
    }
  }

  void _loadFromBoxes() {
    _loadEntityBox<TaskSchedule>(
      box: _tasksBox,
      targetMap: _memTasks,
      fromJson: _taskScheduleFromJson,
      idOf: (t) => t.id,
      entityName: 'task schedule',
    );
    _loadEntityBox<TaskInstance>(
      box: _instancesBox,
      targetMap: _memInstances,
      fromJson: _taskInstanceFromJson,
      idOf: (i) => i.id,
      entityName: 'task instance',
    );
    _loadEntityBox<Recipe>(
      box: _recipesBox,
      targetMap: _memRecipes,
      fromJson: _recipeFromJson,
      idOf: (r) => r.id,
      entityName: 'recipe',
    );

    if (_settingsBox != null && _settingsBox!.isOpen) {
      try {
        final raw = _settingsBox!.get('agile');
        if (raw != null) {
          final data = Map<String, dynamic>.from(raw);
          _memSettings = UserSettings.fromJson(data);
        }
      } catch (e, st) {
        errorHandler?.report(e, stackTrace: st);
        logger?.error(
          'hive',
          'Failed to parse settings from Hive',
          error: e,
          stackTrace: st,
        );
      }
    }

    _memMeta.clear();
    if (_syncMetaBox != null && _syncMetaBox!.isOpen) {
      for (final key in _syncMetaBox!.keys) {
        try {
          final raw = _syncMetaBox!.get(key);
          if (raw != null) {
            _memMeta[key.toString()] = Map<String, dynamic>.from(raw);
          }
        } catch (e, st) {
          errorHandler?.report(e, stackTrace: st);
          logger?.error(
            'hive',
            'Failed to load syncMeta entry "$key" from Hive',
            error: e,
            stackTrace: st,
          );
        }
      }
    }
  }

  void _watchEntityBox<T>({
    required Box<Map>? box,
    required Map<String, T> targetMap,
    required T Function(Map<String, dynamic>) fromJson,
    required String Function(T) idOf,
    required String entityName,
    required VoidCallback onEmit,
  }) {
    if (box == null || !box.isOpen) return;
    _boxWatchSubscriptions.add(
      box.watch().listen((event) {
        if (_isWritingInternally) return;
        if (event.deleted) {
          targetMap.remove(event.key.toString());
        } else if (event.value != null) {
          try {
            final data = Map<String, dynamic>.from(event.value as Map);
            final entity = fromJson(data);
            targetMap[idOf(entity)] = entity;
          } catch (e, st) {
            targetMap.remove(event.key.toString());
            errorHandler?.report(e, stackTrace: st);
            logger?.error(
              'hive',
              'Failed to parse $entityName from box watcher',
              error: e,
              stackTrace: st,
            );
          }
        }
        onEmit();
      }),
    );
  }

  Future<void> _setupBoxWatchers() async {
    await _cancelBoxWatchers();

    _watchEntityBox<TaskSchedule>(
      box: _tasksBox,
      targetMap: _memTasks,
      fromJson: _taskScheduleFromJson,
      idOf: (t) => t.id,
      entityName: 'task schedule',
      onEmit: _emitTasks,
    );
    _watchEntityBox<TaskInstance>(
      box: _instancesBox,
      targetMap: _memInstances,
      fromJson: _taskInstanceFromJson,
      idOf: (i) => i.id,
      entityName: 'task instance',
      onEmit: _emitInstances,
    );
    _watchEntityBox<Recipe>(
      box: _recipesBox,
      targetMap: _memRecipes,
      fromJson: _recipeFromJson,
      idOf: (r) => r.id,
      entityName: 'recipe',
      onEmit: _emitRecipes,
    );

    if (_settingsBox != null && _settingsBox!.isOpen) {
      _boxWatchSubscriptions.add(
        _settingsBox!.watch().listen((event) {
          if (_isWritingInternally) return;
          if (event.value != null && event.key == 'agile') {
            try {
              final data = Map<String, dynamic>.from(event.value as Map);
              _memSettings = UserSettings.fromJson(data);
            } catch (e, st) {
              errorHandler?.report(e, stackTrace: st);
              logger?.error(
                'hive',
                'Failed to parse settings from box watcher',
                error: e,
                stackTrace: st,
              );
            }
          }
          _emitSettings();
        }),
      );
    }

    if (_syncMetaBox != null && _syncMetaBox!.isOpen) {
      _boxWatchSubscriptions.add(
        _syncMetaBox!.watch().listen((event) {
          if (_isWritingInternally) return;
          final key = event.key.toString();
          if (event.deleted) {
            _memMeta.remove(key);
          } else if (event.value is Map) {
            _memMeta[key] = Map<String, dynamic>.from(event.value as Map);
          }
          _emitSyncMeta();
        }),
      );
    }
  }

  Future<void> _cancelBoxWatchers() async {
    final subscriptions = List<StreamSubscription<BoxEvent>>.from(
      _boxWatchSubscriptions,
    );
    _boxWatchSubscriptions.clear();
    await Future.wait(subscriptions.map((s) => s.cancel()));
  }

  void _emitTasks() {
    if (!_tasksSubject.isClosed) {
      _tasksSubject.add(getTasks());
    }
  }

  void _emitInstances() {
    if (!_instancesSubject.isClosed) {
      _instancesSubject.add(getInstances());
    }
  }

  void _emitRecipes() {
    if (!_recipesSubject.isClosed) {
      _recipesSubject.add(getRecipes());
    }
  }

  void _emitSettings() {
    if (!_settingsSubject.isClosed) {
      _settingsSubject.add(getSettings());
    }
  }

  void _emitSyncMeta() {
    if (!_migrationCompletedSubject.isClosed) {
      _migrationCompletedSubject.add(isMigrationCompleted());
    }
    if (!_dirtyTaskIdsSubject.isClosed) {
      _dirtyTaskIdsSubject.add(getDirtyTaskIds());
    }
  }

  Stream<List<TaskSchedule>> watchTasks() => _tasksSubject.stream;
  Stream<List<TaskInstance>> watchInstances() => _instancesSubject.stream;
  Stream<List<Recipe>> watchRecipes() => _recipesSubject.stream;
  Stream<UserSettings> watchSettings() => _settingsSubject.stream;
  Stream<bool> watchMigrationCompleted() => _migrationCompletedSubject.stream;
  Stream<List<String>> watchDirtyTaskIds() => _dirtyTaskIdsSubject.stream;

  UserSettings getSettings() {
    return _memSettings;
  }

  Future<void> saveSettings(UserSettings settings) async {
    _internalWriteDepth++;
    try {
      _memSettings = settings;
      await _executeBoxWrite<Map>(
        boxName: _settingsBoxName,
        getBox: () => _settingsBox,
        setBox: (b) => _settingsBox = b,
        operation: (box) => box.put('agile', settings.toJson()),
        actionLabel: 'saveSettings',
      );
    } finally {
      _internalWriteDepth--;
    }
    _emitSettings();
  }

  Future<void> saveRawSettings(Map<String, dynamic> settings) async {
    _internalWriteDepth++;
    try {
      _memRawSettings = Map<String, dynamic>.from(settings);
      await _executeBoxWrite<Map>(
        boxName: _settingsBoxName,
        getBox: () => _settingsBox,
        setBox: (b) => _settingsBox = b,
        operation: (box) => box.put('agile', settings),
        actionLabel: 'saveRawSettings',
      );
    } finally {
      _internalWriteDepth--;
    }
  }

  List<TaskSchedule> getTasks() {
    return _memTasks.values.toList();
  }

  List<TaskInstance> getInstances() {
    return _memInstances.values.toList();
  }

  Future<void> _deleteEntities<T>({
    required List<String> ids,
    required Map<String, T> memoryMap,
    required String boxName,
    required Box<Map>? Function() getBox,
    required void Function(Box<Map>?) setBox,
    required VoidCallback onEmit,
  }) async {
    if (ids.isEmpty) return;
    _internalWriteDepth++;
    try {
      for (final id in ids) {
        memoryMap.remove(id);
      }
      await _executeBoxWrite<Map>(
        boxName: boxName,
        getBox: getBox,
        setBox: setBox,
        operation: (box) => box.deleteAll(ids),
        actionLabel: 'deleteAll(${ids.length})',
      );
    } finally {
      _internalWriteDepth--;
    }
    onEmit();
  }

  Future<void> _saveEntities<T>({
    required List<T> items,
    required Map<String, T> memoryMap,
    required String boxName,
    required Box<Map>? Function() getBox,
    required void Function(Box<Map>?) setBox,
    required String Function(T) idOf,
    required T Function(T) normalize,
    required Map<String, dynamic> Function(T) serialize,
    required void Function() onEmit,
  }) async {
    if (items.isEmpty) return;
    _internalWriteDepth++;
    try {
      final normalizedItems = items.map(normalize).toList();
      for (final item in normalizedItems) {
        memoryMap[idOf(item)] = item;
      }
      final entries = <String, Map<String, dynamic>>{};
      for (final item in normalizedItems) {
        entries[idOf(item)] = serialize(item);
      }
      await _executeBoxWrite<Map>(
        boxName: boxName,
        getBox: getBox,
        setBox: setBox,
        operation: (box) => box.putAll(entries),
        actionLabel: 'putAll(${entries.length})',
      );
    } finally {
      _internalWriteDepth--;
    }
    onEmit();
  }

  Future<void> saveTask(TaskSchedule task) async {
    await saveTasks([task]);
  }

  Future<void> saveTasks(List<TaskSchedule> tasks) =>
      _saveEntities<TaskSchedule>(
        items: tasks,
        memoryMap: _memTasks,
        boxName: _tasksBoxName,
        getBox: () => _tasksBox,
        setBox: (b) => _tasksBox = b,
        idOf: (task) => task.id,
        normalize: (task) => task.updatedAt.isUtc
            ? task
            : task.copyWith(updatedAt: task.updatedAt.toUtc()),
        serialize: (task) {
          final data = task.toFirestore();
          data['id'] = task.id;
          if (data['updatedAt'] is DateTime) {
            data['updatedAt'] = (data['updatedAt'] as DateTime)
                .toUtc()
                .toIso8601String();
          }
          return data;
        },
        onEmit: _emitTasks,
      );

  Future<void> deleteTask(String id) async {
    await deleteTasks([id]);
  }

  Future<void> deleteTasks(List<String> ids) => _deleteEntities(
    ids: ids,
    memoryMap: _memTasks,
    boxName: _tasksBoxName,
    getBox: () => _tasksBox,
    setBox: (b) => _tasksBox = b,
    onEmit: _emitTasks,
  );

  Future<void> saveInstance(TaskInstance instance) async {
    await saveInstances([instance]);
  }

  Future<void> saveInstances(List<TaskInstance> instances) =>
      _saveEntities<TaskInstance>(
        items: instances,
        memoryMap: _memInstances,
        boxName: _instancesBoxName,
        getBox: () => _instancesBox,
        setBox: (b) => _instancesBox = b,
        idOf: (instance) => instance.id,
        normalize: (instance) {
          if (instance.updatedAt.isUtc &&
              (instance.completedAt == null || instance.completedAt!.isUtc)) {
            return instance;
          }
          return instance.copyWith(
            updatedAt: instance.updatedAt.toUtc(),
            completedAt: instance.completedAt?.toUtc(),
          );
        },
        serialize: (instance) {
          final data = instance.toFirestore();
          data['id'] = instance.id;
          if (data['updatedAt'] is DateTime) {
            data['updatedAt'] = (data['updatedAt'] as DateTime)
                .toUtc()
                .toIso8601String();
          }
          if (data['completedAt'] is DateTime) {
            data['completedAt'] = (data['completedAt'] as DateTime)
                .toUtc()
                .toIso8601String();
          }
          return data;
        },
        onEmit: _emitInstances,
      );

  Future<void> deleteInstance(String id) async {
    await deleteInstances([id]);
  }

  Future<void> deleteInstances(List<String> ids) => _deleteEntities(
    ids: ids,
    memoryMap: _memInstances,
    boxName: _instancesBoxName,
    getBox: () => _instancesBox,
    setBox: (b) => _instancesBox = b,
    onEmit: _emitInstances,
  );

  List<Recipe> getRecipes() {
    return _memRecipes.values.toList();
  }

  Recipe _recipeFromJson(Map<String, dynamic> data) {
    return Recipe.fromJson(data);
  }

  Future<void> saveRecipe(Recipe recipe) async {
    await saveRecipes([recipe]);
  }

  Future<void> saveRecipes(List<Recipe> recipes) => _saveEntities<Recipe>(
    items: recipes,
    memoryMap: _memRecipes,
    boxName: _recipesBoxName,
    getBox: () => _recipesBox,
    setBox: (b) => _recipesBox = b,
    idOf: (recipe) => recipe.id,
    normalize: (recipe) => recipe,
    serialize: (recipe) => recipe.toJson(),
    onEmit: _emitRecipes,
  );

  Future<void> deleteRecipe(String id) async {
    await deleteRecipes([id]);
  }

  Future<void> deleteRecipes(List<String> ids) => _deleteEntities(
    ids: ids,
    memoryMap: _memRecipes,
    boxName: _recipesBoxName,
    getBox: () => _recipesBox,
    setBox: (b) => _recipesBox = b,
    onEmit: _emitRecipes,
  );

  Map<dynamic, dynamic>? _getMetaEntry(String key) {
    if (_syncMetaBox != null && _syncMetaBox!.isOpen) {
      try {
        return _syncMetaBox!.get(key);
      } catch (e, st) {
        _reportBoxError(_syncMetaBoxName, 'get("$key")', e, st);
      }
    }
    return _memMeta[key] as Map<dynamic, dynamic>?;
  }

  Future<void> _putMetaEntryUnlocked(
    String key,
    Map<String, dynamic> value,
  ) async {
    _memMeta[key] = value;
    _internalWriteDepth++;
    try {
      await _executeBoxWrite<Map>(
        boxName: _syncMetaBoxName,
        getBox: () => _syncMetaBox,
        setBox: (b) => _syncMetaBox = b,
        operation: (box) => box.put(key, value),
        actionLabel: 'put("$key")',
      );
    } finally {
      _internalWriteDepth--;
    }
  }

  Future<void> _deleteMetaEntryUnlocked(String key) async {
    _memMeta.remove(key);
    _internalWriteDepth++;
    try {
      await _executeBoxWrite<Map>(
        boxName: _syncMetaBoxName,
        getBox: () => _syncMetaBox,
        setBox: (b) => _syncMetaBox = b,
        operation: (box) => box.delete(key),
        actionLabel: 'delete("$key")',
      );
    } finally {
      _internalWriteDepth--;
    }
  }

  Future<void> _putMetaEntry(String key, Map<String, dynamic> value) {
    return _enqueueSyncMetaWrite(() => _putMetaEntryUnlocked(key, value));
  }

  Future<void> _deleteMetaEntry(String key) {
    return _enqueueSyncMetaWrite(() => _deleteMetaEntryUnlocked(key));
  }

  int _getMetaCounter(String key) {
    final data = _getMetaEntry(key);
    if (data == null) return 0;
    return (data['count'] as num?)?.toInt() ?? 0;
  }

  Future<int> _incrementMetaCounter(String key) {
    return _enqueueSyncMetaWrite(() async {
      final next = _getMetaCounter(key) + 1;
      await _putMetaEntryUnlocked(key, {'count': next});
      return next;
    });
  }

  Future<void> markDirty(String id) async {
    await markDirtyBatch([id]);
  }

  Future<void> markDirtyBatch(List<String> ids) async {
    if (ids.isEmpty) return;
    await _enqueueSyncMetaWrite(() async {
      final dirtyList = getDirtyTaskIds();
      bool changed = false;
      for (final id in ids) {
        if (!dirtyList.contains(id)) {
          dirtyList.add(id);
          changed = true;
        }
      }
      if (changed) {
        await _putMetaEntryUnlocked('dirty_tasks', {'list': dirtyList});
        _emitSyncMeta();
      }
    });
  }

  List<String> getDirtyTaskIds() {
    final data = _getMetaEntry('dirty_tasks');
    if (data == null) return [];
    return List<String>.from(data['list'] ?? []);
  }

  Future<void> clearDirty(String id) async {
    await clearDirtyBatch([id]);
  }

  Future<void> clearDirtyBatch(List<String> ids) async {
    if (ids.isEmpty) return;
    await _enqueueSyncMetaWrite(() async {
      final dirtyList = getDirtyTaskIds();
      final idSet = ids.toSet();
      final prevLength = dirtyList.length;
      dirtyList.removeWhere((id) => idSet.contains(id));
      if (dirtyList.length != prevLength) {
        await _putMetaEntryUnlocked('dirty_tasks', {'list': dirtyList});
        _emitSyncMeta();
      }
    });
  }

  Future<void> clearAllTasksAndInstances() async {
    _memTasks.clear();
    _memInstances.clear();
    _memRecipes.clear();
    _internalWriteDepth++;
    try {
      await _executeBoxWrite<Map>(
        boxName: _tasksBoxName,
        getBox: () => _tasksBox,
        setBox: (b) => _tasksBox = b,
        operation: (box) async => await box.clear(),
        actionLabel: 'clear',
      );
      await _executeBoxWrite<Map>(
        boxName: _instancesBoxName,
        getBox: () => _instancesBox,
        setBox: (b) => _instancesBox = b,
        operation: (box) async => await box.clear(),
        actionLabel: 'clear',
      );
      await _executeBoxWrite<Map>(
        boxName: _recipesBoxName,
        getBox: () => _recipesBox,
        setBox: (b) => _recipesBox = b,
        operation: (box) async => await box.clear(),
        actionLabel: 'clear',
      );
    } finally {
      _internalWriteDepth--;
    }
    _emitTasks();
    _emitInstances();
    _emitRecipes();
  }

  Future<void> purgeFamilyData() async {
    final familyTaskIds = _memTasks.values
        .where((t) => t.isFamily)
        .map((t) => t.id)
        .toList();
    final familyInstanceIds = _memInstances.values
        .where((i) => i.isFamily)
        .map((i) => i.id)
        .toList();
    final familyRecipeIds = _memRecipes.values
        .where((r) => r.isFamily)
        .map((r) => r.id)
        .toList();

    await clearDirtyBatch([
      ...familyTaskIds,
      ...familyInstanceIds,
      ...familyRecipeIds,
    ]);
    await deleteTasks(familyTaskIds);
    await deleteInstances(familyInstanceIds);
    await deleteRecipes(familyRecipeIds);
  }

  Future<void> clearAllDirty() async {
    await _enqueueSyncMetaWrite(() async {
      await _putMetaEntryUnlocked('dirty_tasks', {'list': <String>[]});
      _emitSyncMeta();
    });
  }

  Future<void> resetAllData() async {
    await clearAllTasksAndInstances();
    await clearAllDirty();
    await setMigrationCompleted(false);
    await setActiveUserId(null);
    await _deleteMetaEntry('is_active_premium');
    _internalWriteDepth++;
    try {
      await _executeBoxWrite<Map>(
        boxName: _settingsBoxName,
        getBox: () => _settingsBox,
        setBox: (b) => _settingsBox = b,
        operation: (box) async => await box.clear(),
        actionLabel: 'clear',
      );
      await _executeBoxWrite<dynamic>(
        boxName: _notificationIdsBoxName,
        getBox: () => _notificationIdsBox,
        setBox: (b) => _notificationIdsBox = b,
        operation: (box) async => await box.clear(),
        actionLabel: 'clear',
      );
    } finally {
      _internalWriteDepth--;
    }
    _memSettings = const UserSettings(hoursAvailable: 8.0);
    _memRawSettings = {};
    _emitSettings();
  }

  String? getAppEnvironment() {
    final data = _getMetaEntry('app_environment');
    if (data == null) return null;
    return data['env'] as String?;
  }

  Future<void> setAppEnvironment(String env) async {
    await _putMetaEntry('app_environment', {'env': env});
  }

  bool? getIsActivePremium() {
    final data = _getMetaEntry('is_active_premium');
    if (data == null) return null;
    return data['value'] as bool?;
  }

  Future<void> setIsActivePremium(bool value) async {
    await _putMetaEntry('is_active_premium', {'value': value});
  }

  String? getActiveUserId() {
    final data = _getMetaEntry('active_user_id');
    if (data == null) return null;
    return data['userId'] as String?;
  }

  Future<void> setActiveUserId(String? userId) async {
    if (userId == null) {
      await _deleteMetaEntry('active_user_id');
    } else {
      await _putMetaEntry('active_user_id', {'userId': userId});
    }
  }

  Future<void> setMigrationCompleted(bool completed) async {
    await _putMetaEntry('migration_completed', {'value': completed});
    _emitSyncMeta();
  }

  bool isMigrationCompleted() {
    final data = _getMetaEntry('migration_completed');
    if (data == null) return false;
    return data['value'] == true;
  }

  int getAppLaunchCount() => _getMetaCounter('app_launch_count');

  Future<int> incrementAppLaunchCount() =>
      _incrementMetaCounter('app_launch_count');

  int getTasksCompletedCount() => _getMetaCounter('tasks_completed_count');

  Future<int> incrementTasksCompletedCount() =>
      _incrementMetaCounter('tasks_completed_count');

  @visibleForTesting
  TaskSchedule taskScheduleFromJson(Map<String, dynamic> data) =>
      _taskScheduleFromJson(data);

  @visibleForTesting
  TaskInstance taskInstanceFromJson(Map<String, dynamic> data) =>
      _taskInstanceFromJson(data);

  TaskSchedule _taskScheduleFromJson(Map<String, dynamic> data) =>
      TaskSchedule.fromMap(data, id: data['id'] as String, isFromCache: true);

  TaskInstance _taskInstanceFromJson(Map<String, dynamic> data) =>
      TaskInstance.fromMap(data, id: data['id'] as String, isFromCache: true);

  List<Map<String, dynamic>> _exportEntityBox<T>({
    required Box<Map>? box,
    required Map<String, T> memoryMap,
    required Map<String, dynamic> Function(T) toRawMap,
    required String entityLabel,
  }) {
    final result = <Map<String, dynamic>>[];
    if (box != null && box.isOpen) {
      for (final map in box.values) {
        try {
          result.add(Map<String, dynamic>.from(map));
        } catch (e, stackTrace) {
          debugPrint('Error exporting raw $entityLabel map: $e\n$stackTrace');
        }
      }
    } else {
      for (final entity in memoryMap.values) {
        result.add(toRawMap(entity));
      }
    }
    return result;
  }

  Map<String, dynamic> exportRawState() {
    final tasksList = _exportEntityBox<TaskSchedule>(
      box: _tasksBox,
      memoryMap: _memTasks,
      toRawMap: (task) => {...task.toFirestore(), 'id': task.id},
      entityLabel: 'task',
    );

    final instancesList = _exportEntityBox<TaskInstance>(
      box: _instancesBox,
      memoryMap: _memInstances,
      toRawMap: (instance) => {...instance.toFirestore(), 'id': instance.id},
      entityLabel: 'instance',
    );

    Map<String, dynamic> settingsMap = {};
    if (_settingsBox != null && _settingsBox!.isOpen) {
      try {
        final raw = _settingsBox!.get('agile');
        if (raw != null) {
          settingsMap = Map<String, dynamic>.from(raw);
        } else {
          settingsMap = {..._memSettings.toJson(), ..._memRawSettings};
        }
      } catch (e, stackTrace) {
        debugPrint('Error exporting raw settings map: $e\n$stackTrace');
        settingsMap = {..._memSettings.toJson(), ..._memRawSettings};
      }
    } else {
      settingsMap = {..._memSettings.toJson(), ..._memRawSettings};
    }

    final recipesList = _exportEntityBox<Recipe>(
      box: _recipesBox,
      memoryMap: _memRecipes,
      toRawMap: (recipe) => recipe.toJson(),
      entityLabel: 'recipe',
    );

    return {
      'inMemoryFallback': isFallbackInMemoryMode,
      'tasks': tasksList,
      'instances': instancesList,
      'recipes': recipesList,
      'syncMeta': {
        'dirty_tasks': getDirtyTaskIds(),
        'migration_completed': isMigrationCompleted(),
      },
      'settings': settingsMap,
    };
  }

  Future<void> _closeBoxSafely(Box<dynamic>? box) async {
    if (box == null || !box.isOpen) return;
    try {
      await box.close();
    } catch (_) {
      // Ignore already-closed file handle errors during shutdown.
    }
  }

  Future<void> dispose({bool closeBoxes = false}) async {
    try {
      // Wait for any queued syncMeta writes to settle before closing boxes.
      await _syncMetaWriteQueue.catchError((_) {});
      await _cancelBoxWatchers();
      if (closeBoxes) {
        final boxes = <Box<dynamic>?>[
          _tasksBox,
          _instancesBox,
          _syncMetaBox,
          _settingsBox,
          _recipesBox,
          _notificationIdsBox,
        ];
        _tasksBox = null;
        _instancesBox = null;
        _syncMetaBox = null;
        _settingsBox = null;
        _recipesBox = null;
        _notificationIdsBox = null;
        for (final box in boxes) {
          await _closeBoxSafely(box);
        }
      }
    } finally {
      await _tasksSubject.close();
      await _instancesSubject.close();
      await _recipesSubject.close();
      await _settingsSubject.close();
      await _migrationCompletedSubject.close();
      await _dirtyTaskIdsSubject.close();
    }
  }
}
