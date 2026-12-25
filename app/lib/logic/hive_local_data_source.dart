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

  static const List<String> _allBoxNames = [
    _tasksBoxName,
    _instancesBoxName,
    _syncMetaBoxName,
    _settingsBoxName,
    _recipesBoxName,
    _notificationIdsBoxName,
  ];

  ErrorHandler? _errorHandler;
  AppLogger? _logger;

  ErrorHandler? get errorHandler => _errorHandler;
  AppLogger? get logger => _logger;

  Box<Map>? _tasksBox;
  Box<Map>? _instancesBox;
  Box<Map>? _syncMetaBox;
  Box<Map>? _settingsBox;
  Box<Map>? _recipesBox;
  Box<dynamic>? _notificationIdsBox;

  final Map<String, StreamSubscription<BoxEvent>> _boxWatchSubscriptions = {};

  /// Optional test hook to override box opening during recovery tests.
  @visibleForTesting
  Future<Box<dynamic>> Function(String boxName)? boxOpenerOverride;

  HiveLocalDataSource({ErrorHandler? errorHandler, AppLogger? logger})
    : _errorHandler = errorHandler,
      _logger = logger;

  /// Attaches production [ErrorHandler] and [AppLogger] after the root
  /// [ProviderContainer] is constructed (since [HiveLocalDataSource] is
  /// initialized before [runApp]).
  void attachObservability({ErrorHandler? errorHandler, AppLogger? logger}) {
    if (errorHandler != null) {
      _errorHandler = errorHandler;
    }
    if (logger != null) {
      _logger = logger;
    }
  }

  @visibleForTesting
  void setSyncMetaBoxForTesting(Box<Map>? box) {
    _syncMetaBox = box;
  }

  @visibleForTesting
  void setTasksBoxForTesting(Box<Map>? box) {
    _tasksBox = box;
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
  bool _isDisposed = false;

  final Map<String, int> _internalWriteDepthByBox = {};
  bool _isWritingInternallyTo(String boxName) =>
      (_internalWriteDepthByBox[boxName] ?? 0) > 0;

  Future<T> _runInternalWrite<T>(
    String boxName,
    Future<T> Function() action,
  ) async {
    _internalWriteDepthByBox[boxName] =
        (_internalWriteDepthByBox[boxName] ?? 0) + 1;
    try {
      return await action();
    } finally {
      final remaining = (_internalWriteDepthByBox[boxName] ?? 1) - 1;
      if (remaining <= 0) {
        _internalWriteDepthByBox.remove(boxName);
      } else {
        _internalWriteDepthByBox[boxName] = remaining;
      }
    }
  }

  final Map<String, Future<void>> _boxWriteQueues = {};

  Future<T> _enqueueBoxWrite<T>(String boxName, Future<T> Function() action) {
    final completer = Completer<T>();
    final previous = _boxWriteQueues[boxName] ?? Future<void>.value();
    final next = previous.then((_) async {
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    _boxWriteQueues[boxName] = next;
    next.whenComplete(() {
      if (identical(_boxWriteQueues[boxName], next)) {
        _boxWriteQueues.remove(boxName);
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
    _errorHandler?.report(error, stackTrace: stackTrace);
    if (_logger != null) {
      _logger!.error(
        'hive',
        'Hive box "$boxName" failed during $actionLabel',
        error: error,
        stackTrace: stackTrace,
      );
    } else {
      debugPrint('Hive box "$boxName" failed during $actionLabel: $error');
    }
  }

  Future<Box<T>> _openBox<T>(String boxName) async {
    final override = boxOpenerOverride;
    if (override != null) {
      return (await override(boxName)) as Box<T>;
    }
    return Hive.openBox<T>(boxName);
  }

  Future<({Box<T>? box, bool recreated})> _openBoxSafely<T>(
    String boxName,
  ) async {
    try {
      return (box: await _openBox<T>(boxName), recreated: false);
    } catch (e, st) {
      _errorHandler?.report(e, stackTrace: st);
      if (_logger != null) {
        _logger!.error(
          'hive',
          'Box "$boxName" opening failed. Re-creating clean box.',
          error: e,
          stackTrace: st,
        );
      } else {
        debugPrint('Box "$boxName" opening failed. Re-creating clean box: $e');
      }
      try {
        await Hive.deleteBoxFromDisk(boxName);
        return (box: await _openBox<T>(boxName), recreated: true);
      } catch (err, stack) {
        _errorHandler?.report(err, stackTrace: stack);
        if (_logger != null) {
          _logger!.error(
            'hive',
            'Failed to recreate box "$boxName"',
            error: err,
            stackTrace: stack,
          );
        } else {
          debugPrint('Failed to recreate box "$boxName": $err');
        }
        return (box: null, recreated: false);
      }
    }
  }

  Map<String, dynamic> _serializeTask(TaskSchedule task) {
    final data = task.toFirestore();
    data['id'] = task.id;
    if (data['updatedAt'] is DateTime) {
      data['updatedAt'] = (data['updatedAt'] as DateTime)
          .toUtc()
          .toIso8601String();
    }
    return data;
  }

  Map<String, dynamic> _serializeInstance(TaskInstance instance) {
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
  }

  Map<String, dynamic> _serializeRecipe(Recipe recipe) => recipe.toJson();

  Future<void> _rehydrateBox(String boxName, Box<dynamic> box) async {
    switch (boxName) {
      case _tasksBoxName:
        if (_memTasks.isNotEmpty) {
          await (box as Box<Map>).putAll({
            for (final entry in _memTasks.entries)
              entry.key: _serializeTask(entry.value),
          });
        }
      case _instancesBoxName:
        if (_memInstances.isNotEmpty) {
          await (box as Box<Map>).putAll({
            for (final entry in _memInstances.entries)
              entry.key: _serializeInstance(entry.value),
          });
        }
      case _recipesBoxName:
        if (_memRecipes.isNotEmpty) {
          await (box as Box<Map>).putAll({
            for (final entry in _memRecipes.entries)
              entry.key: _serializeRecipe(entry.value),
          });
        }
      case _settingsBoxName:
        final merged = {..._memSettings.toJson(), ..._memRawSettings};
        if (merged.isNotEmpty) {
          await (box as Box<Map>).put('agile', merged);
        }
      case _syncMetaBoxName:
        if (_memMeta.isNotEmpty) {
          final entries = <String, Map<String, dynamic>>{};
          for (final entry in _memMeta.entries) {
            if (entry.value is Map) {
              entries[entry.key] = Map<String, dynamic>.from(
                entry.value as Map,
              );
            }
          }
          if (entries.isNotEmpty) {
            await (box as Box<Map>).putAll(entries);
          }
        }
      case _notificationIdsBoxName:
        break;
    }
  }

  Future<Box<T>?> _recoverBox<T>(
    String boxName,
    Box<T> brokenBox,
    Box<T>? Function() getBox,
    void Function(Box<T>?) setBox,
  ) async {
    if (_isDisposed) return null;
    if (!identical(getBox(), brokenBox)) {
      return getBox();
    }

    await _cancelBoxWatcher(boxName);
    setBox(null);
    try {
      if (brokenBox.isOpen) {
        // BoxBaseImpl.close() marks the box closed and unregisters it from Hive
        // before calling backend.close(), so even if closing the underlying
        // RandomAccessFile throws FileSystemException, Hive will open a fresh
        // backend on the subsequent openBox call.
        //
        // Note: Hive 2.2.3's StorageBackendVm._closeInternal() closes readRaf
        // before writeRaf/lockRaf, so a partial close failure can still leak a
        // descriptor; preventing concurrent multi-isolate access via
        // HiveIsolateCoordinator remains the primary defense.
        await brokenBox.close();
      }
    } catch (_) {
      // Ignore close failures on already-closed file handles.
    }

    if (_isDisposed) return null;

    final openResult = await _openBoxSafely<T>(boxName);
    final reopened = openResult.box;
    if (_isDisposed) {
      await _closeBoxSafely(reopened);
      return null;
    }

    if (reopened != null && reopened.isOpen) {
      if (openResult.recreated || reopened.isEmpty) {
        try {
          await _rehydrateBox(boxName, reopened);
        } catch (e, st) {
          _reportBoxError(boxName, 'rehydrate', e, st);
          await _closeBoxSafely(reopened);
          return null;
        }
      }
      if (_isDisposed) {
        await _closeBoxSafely(reopened);
        return null;
      }
      setBox(reopened);
      await _attachBoxWatcher(boxName);
    }
    return reopened;
  }

  /// Must be called while holding the per-box queue for [boxName].
  Future<void> _executeBoxWriteUnlocked<T>({
    required String boxName,
    required Box<T>? Function() getBox,
    required void Function(Box<T>?) setBox,
    required Future<void> Function(Box<T> box) operation,
    required String actionLabel,
  }) async {
    if (_isDisposed) return;
    final box = getBox();
    if (box == null || !box.isOpen) return;
    try {
      await operation(box);
    } catch (e, st) {
      if (e is! FileSystemException && e is! HiveError) {
        rethrow;
      }
      _reportBoxError(boxName, actionLabel, e, st);
      final reopened = await _recoverBox<T>(boxName, box, getBox, setBox);
      if (_isDisposed) return;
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
          await _cancelBoxWatcher(boxName);
          setBox(null);
          await _closeBoxSafely(reopened);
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
      _tasksBox = results[0].box as Box<Map>?;
      _instancesBox = results[1].box as Box<Map>?;
      _syncMetaBox = results[2].box as Box<Map>?;
      _settingsBox = results[3].box as Box<Map>?;
      _recipesBox = results[4].box as Box<Map>?;
      _notificationIdsBox = results[5].box;
    } catch (e, st) {
      isFallbackInMemoryMode = true;
      _errorHandler?.report(e, stackTrace: st);
      if (_logger != null) {
        _logger!.error(
          'hive',
          'Hive storage failed to initialize. Falling back to in-memory mode',
          error: e,
          stackTrace: st,
        );
      } else {
        debugPrint(
          'Hive storage failed to initialize. Falling back to in-memory mode: $e',
        );
      }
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
        _errorHandler?.report(e, stackTrace: st);
        _logger?.error(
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
        _errorHandler?.report(e, stackTrace: st);
        _logger?.error(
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
          _errorHandler?.report(e, stackTrace: st);
          _logger?.error(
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
    required String boxName,
    required Box<Map>? box,
    required Map<String, T> targetMap,
    required T Function(Map<String, dynamic>) fromJson,
    required String Function(T) idOf,
    required String entityName,
    required VoidCallback onEmit,
  }) {
    if (box == null || !box.isOpen) return;
    _boxWatchSubscriptions[boxName] = box.watch().listen((event) {
      if (_isWritingInternallyTo(boxName)) return;
      if (event.deleted) {
        targetMap.remove(event.key.toString());
      } else if (event.value != null) {
        try {
          final data = Map<String, dynamic>.from(event.value as Map);
          final entity = fromJson(data);
          targetMap[idOf(entity)] = entity;
        } catch (e, st) {
          targetMap.remove(event.key.toString());
          _errorHandler?.report(e, stackTrace: st);
          _logger?.error(
            'hive',
            'Failed to parse $entityName from box watcher',
            error: e,
            stackTrace: st,
          );
        }
      }
      onEmit();
    });
  }

  Future<void> _attachBoxWatcher(String boxName) async {
    await _cancelBoxWatcher(boxName);
    if (_isDisposed) return;

    switch (boxName) {
      case _tasksBoxName:
        _watchEntityBox<TaskSchedule>(
          boxName: _tasksBoxName,
          box: _tasksBox,
          targetMap: _memTasks,
          fromJson: _taskScheduleFromJson,
          idOf: (t) => t.id,
          entityName: 'task schedule',
          onEmit: _emitTasks,
        );
      case _instancesBoxName:
        _watchEntityBox<TaskInstance>(
          boxName: _instancesBoxName,
          box: _instancesBox,
          targetMap: _memInstances,
          fromJson: _taskInstanceFromJson,
          idOf: (i) => i.id,
          entityName: 'task instance',
          onEmit: _emitInstances,
        );
      case _recipesBoxName:
        _watchEntityBox<Recipe>(
          boxName: _recipesBoxName,
          box: _recipesBox,
          targetMap: _memRecipes,
          fromJson: _recipeFromJson,
          idOf: (r) => r.id,
          entityName: 'recipe',
          onEmit: _emitRecipes,
        );
      case _settingsBoxName:
        if (_settingsBox != null && _settingsBox!.isOpen) {
          _boxWatchSubscriptions[_settingsBoxName] = _settingsBox!
              .watch()
              .listen((event) {
                if (_isWritingInternallyTo(_settingsBoxName)) return;
                if (event.value != null && event.key == 'agile') {
                  try {
                    final data = Map<String, dynamic>.from(event.value as Map);
                    _memSettings = UserSettings.fromJson(data);
                  } catch (e, st) {
                    _errorHandler?.report(e, stackTrace: st);
                    _logger?.error(
                      'hive',
                      'Failed to parse settings from box watcher',
                      error: e,
                      stackTrace: st,
                    );
                  }
                }
                _emitSettings();
              });
        }
      case _syncMetaBoxName:
        if (_syncMetaBox != null && _syncMetaBox!.isOpen) {
          _boxWatchSubscriptions[_syncMetaBoxName] = _syncMetaBox!
              .watch()
              .listen((event) {
                if (_isWritingInternallyTo(_syncMetaBoxName)) return;
                final key = event.key.toString();
                if (event.deleted) {
                  _memMeta.remove(key);
                } else if (event.value is Map) {
                  _memMeta[key] = Map<String, dynamic>.from(event.value as Map);
                }
                _emitSyncMeta();
              });
        }
      case _notificationIdsBoxName:
        break;
    }
  }

  Future<void> _setupBoxWatchers() async {
    await _cancelAllBoxWatchers();
    await _attachBoxWatcher(_tasksBoxName);
    await _attachBoxWatcher(_instancesBoxName);
    await _attachBoxWatcher(_recipesBoxName);
    await _attachBoxWatcher(_settingsBoxName);
    await _attachBoxWatcher(_syncMetaBoxName);
  }

  Future<void> _cancelBoxWatcher(String boxName) async {
    final sub = _boxWatchSubscriptions.remove(boxName);
    if (sub != null) {
      await sub.cancel();
    }
  }

  Future<void> _cancelAllBoxWatchers() async {
    final subscriptions = _boxWatchSubscriptions.values.toList();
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

  Future<void> saveSettings(UserSettings settings) {
    if (_isDisposed) return Future<void>.value();
    _memSettings = settings;
    return _enqueueBoxWrite(_settingsBoxName, () async {
      if (_isDisposed) return;
      await _runInternalWrite(_settingsBoxName, () async {
        await _executeBoxWriteUnlocked<Map>(
          boxName: _settingsBoxName,
          getBox: () => _settingsBox,
          setBox: (b) => _settingsBox = b,
          operation: (box) => box.put('agile', settings.toJson()),
          actionLabel: 'saveSettings',
        );
      });
      _emitSettings();
    });
  }

  Future<void> saveRawSettings(Map<String, dynamic> settings) {
    if (_isDisposed) return Future<void>.value();
    _memRawSettings = Map<String, dynamic>.from(settings);
    return _enqueueBoxWrite(_settingsBoxName, () async {
      if (_isDisposed) return;
      await _runInternalWrite(_settingsBoxName, () async {
        await _executeBoxWriteUnlocked<Map>(
          boxName: _settingsBoxName,
          getBox: () => _settingsBox,
          setBox: (b) => _settingsBox = b,
          operation: (box) => box.put('agile', settings),
          actionLabel: 'saveRawSettings',
        );
      });
    });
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
    if (ids.isEmpty || _isDisposed) return;
    for (final id in ids) {
      memoryMap.remove(id);
    }
    await _enqueueBoxWrite(boxName, () async {
      if (_isDisposed) return;
      await _runInternalWrite(boxName, () async {
        await _executeBoxWriteUnlocked<Map>(
          boxName: boxName,
          getBox: getBox,
          setBox: setBox,
          operation: (box) => box.deleteAll(ids),
          actionLabel: 'deleteAll(${ids.length})',
        );
      });
      onEmit();
    });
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
    if (items.isEmpty || _isDisposed) return;
    final normalizedItems = items.map(normalize).toList();
    for (final item in normalizedItems) {
      memoryMap[idOf(item)] = item;
    }
    final entries = <String, Map<String, dynamic>>{};
    for (final item in normalizedItems) {
      entries[idOf(item)] = serialize(item);
    }
    await _enqueueBoxWrite(boxName, () async {
      if (_isDisposed) return;
      await _runInternalWrite(boxName, () async {
        await _executeBoxWriteUnlocked<Map>(
          boxName: boxName,
          getBox: getBox,
          setBox: setBox,
          operation: (box) => box.putAll(entries),
          actionLabel: 'putAll(${entries.length})',
        );
      });
      onEmit();
    });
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
        serialize: _serializeTask,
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
        serialize: _serializeInstance,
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
    serialize: _serializeRecipe,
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
    final value = _memMeta[key];
    if (value is Map) return value;
    return null;
  }

  Future<void> _putMetaEntryUnlocked(
    String key,
    Map<String, dynamic> value,
  ) async {
    if (_isDisposed) return;
    _memMeta[key] = value;
    await _runInternalWrite(_syncMetaBoxName, () async {
      await _executeBoxWriteUnlocked<Map>(
        boxName: _syncMetaBoxName,
        getBox: () => _syncMetaBox,
        setBox: (b) => _syncMetaBox = b,
        operation: (box) => box.put(key, value),
        actionLabel: 'put("$key")',
      );
    });
  }

  Future<void> _deleteMetaEntryUnlocked(String key) async {
    if (_isDisposed) return;
    _memMeta.remove(key);
    await _runInternalWrite(_syncMetaBoxName, () async {
      await _executeBoxWriteUnlocked<Map>(
        boxName: _syncMetaBoxName,
        getBox: () => _syncMetaBox,
        setBox: (b) => _syncMetaBox = b,
        operation: (box) => box.delete(key),
        actionLabel: 'delete("$key")',
      );
    });
  }

  Future<void> _putMetaEntry(String key, Map<String, dynamic> value) {
    return _enqueueBoxWrite(
      _syncMetaBoxName,
      () => _putMetaEntryUnlocked(key, value),
    );
  }

  Future<void> _deleteMetaEntry(String key) {
    return _enqueueBoxWrite(
      _syncMetaBoxName,
      () => _deleteMetaEntryUnlocked(key),
    );
  }

  int _getMetaCounter(String key) {
    final data = _getMetaEntry(key);
    if (data == null) return 0;
    return (data['count'] as num?)?.toInt() ?? 0;
  }

  Future<int> _incrementMetaCounter(String key) {
    return _enqueueBoxWrite(_syncMetaBoxName, () async {
      if (_isDisposed) return _getMetaCounter(key);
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
    await _enqueueBoxWrite(_syncMetaBoxName, () async {
      if (_isDisposed) return;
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
    await _enqueueBoxWrite(_syncMetaBoxName, () async {
      if (_isDisposed) return;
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
    if (_isDisposed) return;
    _memTasks.clear();
    _memInstances.clear();
    _memRecipes.clear();
    await Future.wait([
      _enqueueBoxWrite(_tasksBoxName, () async {
        if (_isDisposed) return;
        await _runInternalWrite(_tasksBoxName, () async {
          await _executeBoxWriteUnlocked<Map>(
            boxName: _tasksBoxName,
            getBox: () => _tasksBox,
            setBox: (b) => _tasksBox = b,
            operation: (box) async => await box.clear(),
            actionLabel: 'clear',
          );
        });
        _emitTasks();
      }),
      _enqueueBoxWrite(_instancesBoxName, () async {
        if (_isDisposed) return;
        await _runInternalWrite(_instancesBoxName, () async {
          await _executeBoxWriteUnlocked<Map>(
            boxName: _instancesBoxName,
            getBox: () => _instancesBox,
            setBox: (b) => _instancesBox = b,
            operation: (box) async => await box.clear(),
            actionLabel: 'clear',
          );
        });
        _emitInstances();
      }),
      _enqueueBoxWrite(_recipesBoxName, () async {
        if (_isDisposed) return;
        await _runInternalWrite(_recipesBoxName, () async {
          await _executeBoxWriteUnlocked<Map>(
            boxName: _recipesBoxName,
            getBox: () => _recipesBox,
            setBox: (b) => _recipesBox = b,
            operation: (box) async => await box.clear(),
            actionLabel: 'clear',
          );
        });
        _emitRecipes();
      }),
    ]);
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
    await _enqueueBoxWrite(_syncMetaBoxName, () async {
      if (_isDisposed) return;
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
    await _enqueueBoxWrite(_settingsBoxName, () async {
      if (_isDisposed) return;
      _memSettings = const UserSettings(hoursAvailable: 8.0);
      _memRawSettings = {};
      await _runInternalWrite(_settingsBoxName, () async {
        await _executeBoxWriteUnlocked<Map>(
          boxName: _settingsBoxName,
          getBox: () => _settingsBox,
          setBox: (b) => _settingsBox = b,
          operation: (box) async => await box.clear(),
          actionLabel: 'clear',
        );
      });
      _emitSettings();
    });
    await _enqueueBoxWrite(_notificationIdsBoxName, () async {
      if (_isDisposed) return;
      await _runInternalWrite(_notificationIdsBoxName, () async {
        await _executeBoxWriteUnlocked<dynamic>(
          boxName: _notificationIdsBoxName,
          getBox: () => _notificationIdsBox,
          setBox: (b) => _notificationIdsBox = b,
          operation: (box) async => await box.clear(),
          actionLabel: 'clear',
        );
      });
    });
  }

  String? getAppEnvironment() {
    final data = _getMetaEntry('app_environment');
    if (data == null) return null;
    return data['env'] as String?;
  }

  Future<void> setAppEnvironment(String env) async {
    await _putMetaEntry('app_environment', {'env': env});
  }

  String? getFcmDeviceId() {
    final data = _getMetaEntry('fcm_device_id');
    if (data == null) return null;
    final raw = data['id'];
    return (raw is String && raw.isNotEmpty) ? raw : null;
  }

  Future<void> setFcmDeviceId(String deviceId) async {
    await _putMetaEntry('fcm_device_id', {'id': deviceId});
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
    await _enqueueBoxWrite(_syncMetaBoxName, () async {
      if (_isDisposed) return;
      await _putMetaEntryUnlocked('migration_completed', {'value': completed});
      _emitSyncMeta();
    });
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
    if (box != null && box.isOpen) {
      try {
        final result = <Map<String, dynamic>>[];
        for (final map in box.values) {
          try {
            result.add(Map<String, dynamic>.from(map));
          } catch (e, stackTrace) {
            debugPrint('Error exporting raw $entityLabel map: $e\n$stackTrace');
          }
        }
        return result;
      } catch (e, stackTrace) {
        debugPrint(
          'Error reading $entityLabel box during export, falling back to memory: $e\n$stackTrace',
        );
      }
    }
    return [for (final entity in memoryMap.values) toRawMap(entity)];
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
    _isDisposed = true;
    try {
      // Wait for all queued per-box writes to settle before closing boxes.
      while (_boxWriteQueues.isNotEmpty) {
        final pending = List<Future<void>>.from(_boxWriteQueues.values);
        _boxWriteQueues.clear();
        await Future.wait(pending.map((f) => f.catchError((_) {})));
      }
      await _cancelAllBoxWatchers();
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
        // Also close any app box that may still be registered in Hive (for
        // example if another helper opened notificationIdsBox directly).
        for (final boxName in _allBoxNames) {
          try {
            if (Hive.isBoxOpen(boxName)) {
              await _closeBoxSafely(Hive.box<dynamic>(boxName));
            }
          } catch (_) {}
        }
      }
    } finally {
      if (!_tasksSubject.isClosed) await _tasksSubject.close();
      if (!_instancesSubject.isClosed) await _instancesSubject.close();
      if (!_recipesSubject.isClosed) await _recipesSubject.close();
      if (!_settingsSubject.isClosed) await _settingsSubject.close();
      if (!_migrationCompletedSubject.isClosed) {
        await _migrationCompletedSubject.close();
      }
      if (!_dirtyTaskIdsSubject.isClosed) await _dirtyTaskIdsSubject.close();
    }
  }
}
