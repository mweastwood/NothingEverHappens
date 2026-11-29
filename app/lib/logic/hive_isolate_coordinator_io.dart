import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Coordinates Hive file access between the foreground Flutter UI isolate and
/// Android/iOS WorkManager background isolates running in the same OS process.
///
/// Hive 2.x uses `fcntl` file locks which are per-process on POSIX/Android, so
/// two Dart isolates in the same process can open and compact the same `.hive`
/// files simultaneously—causing `StorageBackendVm.compact()` to fail after
/// closing `readRaf`/`writeRaf` and leaving subsequent writes throwing
/// `FileSystemException: File closed`.
class HiveIsolateCoordinator {
  HiveIsolateCoordinator._();

  @visibleForTesting
  static const String foregroundPortName =
      'nothing_ever_happens_foreground_isolate';

  @visibleForTesting
  static const String backgroundBusyPortName =
      'nothing_ever_happens_background_hive_busy';

  static ReceivePort? _foregroundPort;
  static ReceivePort? _backgroundBusyPort;
  static final List<SendPort> _backgroundWaiters = [];

  /// Registers the main foreground UI isolate so background workers know the
  /// foreground app already owns the Hive boxes in this process.
  static void registerForegroundIsolate() {
    unregisterForegroundIsolate();
    final port = ReceivePort();
    _foregroundPort = port;
    IsolateNameServer.removePortNameMapping(foregroundPortName);
    IsolateNameServer.registerPortWithName(port.sendPort, foregroundPortName);
  }

  /// Unregisters the foreground UI isolate (primarily for tests / shutdown).
  static void unregisterForegroundIsolate() {
    IsolateNameServer.removePortNameMapping(foregroundPortName);
    _foregroundPort?.close();
    _foregroundPort = null;
  }

  /// Returns `true` if a foreground UI isolate is currently registered in this
  /// process.
  static bool isForegroundIsolateActive() {
    return IsolateNameServer.lookupPortByName(foregroundPortName) != null;
  }

  /// Marks that a headless background worker isolate is actively using Hive.
  ///
  /// Any foreground isolate starting up while this is active can send a reply
  /// [SendPort] to [backgroundBusyPortName] and will be notified once
  /// [clearBackgroundWorkerBusy] is called.
  static void markBackgroundWorkerBusy() {
    clearBackgroundWorkerBusy();
    final port = ReceivePort();
    _backgroundBusyPort = port;
    port.listen((message) {
      if (message is SendPort) {
        _backgroundWaiters.add(message);
      }
    });
    IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
    IsolateNameServer.registerPortWithName(
      port.sendPort,
      backgroundBusyPortName,
    );
  }

  /// Clears the headless background worker busy flag and wakes any foreground
  /// isolate waiting for Hive boxes to close.
  static void clearBackgroundWorkerBusy() {
    IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
    for (final waiter in List<SendPort>.from(_backgroundWaiters)) {
      waiter.send('done');
    }
    _backgroundWaiters.clear();
    _backgroundBusyPort?.close();
    _backgroundBusyPort = null;
  }

  /// Waits for any currently running headless background worker isolate to
  /// finish closing its Hive boxes before the foreground isolate opens them.
  static Future<void> waitForBackgroundWorkerToFinish({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final busyPort = IsolateNameServer.lookupPortByName(backgroundBusyPortName);
    if (busyPort == null) return;

    final replyPort = ReceivePort();
    final completer = Completer<void>();
    Timer? pollTimer;
    Timer? timeoutTimer;

    void finish() {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }

    final sub = replyPort.listen((_) => finish());
    try {
      busyPort.send(replyPort.sendPort);

      // Re-check immediately in case the background worker cleared its busy
      // port between lookup and send.
      if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) == null) {
        finish();
      } else {
        pollTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
          if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) ==
              null) {
            finish();
          }
        });
        timeoutTimer = Timer(timeout, finish);
      }

      await completer.future;
    } finally {
      pollTimer?.cancel();
      timeoutTimer?.cancel();
      await sub.cancel();
      replyPort.close();
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    unregisterForegroundIsolate();
    clearBackgroundWorkerBusy();
  }
}
