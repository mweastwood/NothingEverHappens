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

  static Future<bool> _pingPort(
    SendPort port,
    Object? Function(SendPort replyPort) buildMessage,
    String expectedReply,
    Duration timeout,
  ) async {
    final replyPort = ReceivePort();
    final completer = Completer<bool>();
    Timer? timer;

    final sub = replyPort.listen((message) {
      if (message == expectedReply && !completer.isCompleted) {
        completer.complete(true);
      }
    });

    try {
      port.send(buildMessage(replyPort.sendPort));
      timer = Timer(timeout, () {
        if (!completer.isCompleted) {
          completer.complete(false);
        }
      });
      return await completer.future;
    } catch (_) {
      return false;
    } finally {
      timer?.cancel();
      await sub.cancel();
      replyPort.close();
    }
  }

  /// Registers the main foreground UI isolate so background workers know the
  /// foreground app already owns the Hive boxes in this process.
  ///
  /// The registered [ReceivePort] replies `'alive'` to liveness pings so
  /// background workers can distinguish a live UI isolate from a stale
  /// [IsolateNameServer] entry left behind after Android destroys the Activity
  /// / FlutterEngine while keeping the OS process alive.
  static void registerForegroundIsolate() {
    final existing = _foregroundPort;
    if (existing != null &&
        IsolateNameServer.lookupPortByName(foregroundPortName) ==
            existing.sendPort) {
      return;
    }
    unregisterForegroundIsolate();
    final port = ReceivePort();
    _foregroundPort = port;
    port.listen((message) {
      if (message is SendPort) {
        message.send('alive');
      }
    });
    IsolateNameServer.removePortNameMapping(foregroundPortName);
    IsolateNameServer.registerPortWithName(port.sendPort, foregroundPortName);
  }

  /// Unregisters the foreground UI isolate (e.g. on engine detach or in tests).
  static void unregisterForegroundIsolate() {
    final owned = _foregroundPort;
    _foregroundPort = null;
    if (owned != null &&
        IsolateNameServer.lookupPortByName(foregroundPortName) ==
            owned.sendPort) {
      IsolateNameServer.removePortNameMapping(foregroundPortName);
    }
    owned?.close();
  }

  /// Returns `true` if a live foreground UI isolate is currently registered in
  /// this process.
  ///
  /// If a registered [SendPort] fails to answer a liveness ping within
  /// [pingTimeout] (for example after an Android Activity / FlutterEngine
  /// teardown without `unregisterForegroundIsolate`), the stale mapping is
  /// removed and `false` is returned.
  static Future<bool> isForegroundIsolateActive({
    Duration pingTimeout = const Duration(milliseconds: 250),
  }) async {
    final port = IsolateNameServer.lookupPortByName(foregroundPortName);
    if (port == null) return false;
    if (_foregroundPort != null && port == _foregroundPort!.sendPort) {
      return true;
    }
    final alive = await _pingPort(
      port,
      (replyPort) => replyPort,
      'alive',
      pingTimeout,
    );
    if (!alive &&
        IsolateNameServer.lookupPortByName(foregroundPortName) == port) {
      IsolateNameServer.removePortNameMapping(foregroundPortName);
    }
    return alive;
  }

  /// Atomically acquires the headless background worker busy registration so
  /// neither the foreground isolate nor another overlapping background worker
  /// opens Hive boxes concurrently.
  ///
  /// Returns `true` if this isolate acquired the busy lock, or `false` if
  /// another live background worker already holds it. If a stale mapping from
  /// a dead background isolate is found (fails to reply within [pingTimeout]),
  /// it is evicted and registration is retried.
  ///
  /// When the foreground isolate calls [waitForBackgroundWorkerToFinish], the
  /// busy port immediately sends `'ack'` and invokes [onForegroundRequested] so
  /// the background worker can abort pending work and close Hive promptly.
  static Future<bool> tryAcquireBackgroundWorkerBusy({
    VoidCallback? onForegroundRequested,
    Duration pingTimeout = const Duration(milliseconds: 250),
  }) async {
    if (_backgroundBusyPort != null &&
        IsolateNameServer.lookupPortByName(backgroundBusyPortName) ==
            _backgroundBusyPort!.sendPort) {
      return false;
    }

    final port = ReceivePort();
    port.listen((message) {
      if (_backgroundBusyPort != port) return;
      if (message is List && message.length == 2 && message[1] is SendPort) {
        final command = message[0];
        final replyPort = message[1] as SendPort;
        if (command == 'ping') {
          replyPort.send('alive');
        } else if (command == 'wait') {
          replyPort.send('ack');
          _backgroundWaiters.add(replyPort);
          onForegroundRequested?.call();
        }
      } else if (message is SendPort) {
        message.send('ack');
        _backgroundWaiters.add(message);
        onForegroundRequested?.call();
      }
    });

    for (var attempt = 0; attempt < 2; attempt++) {
      if (IsolateNameServer.registerPortWithName(
        port.sendPort,
        backgroundBusyPortName,
      )) {
        _backgroundBusyPort = port;
        return true;
      }

      final existing = IsolateNameServer.lookupPortByName(
        backgroundBusyPortName,
      );
      if (existing == null) {
        continue;
      }

      final alive = await _pingPort(
        existing,
        (replyPort) => <Object>['ping', replyPort],
        'alive',
        pingTimeout,
      );
      if (alive) {
        port.close();
        return false;
      }

      // Evict stale mapping left behind by a killed background worker only if
      // the mapping still points to the dead port we probed.
      if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) ==
          existing) {
        IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
      }
    }

    port.close();
    return false;
  }

  /// Clears the headless background worker busy flag and wakes any foreground
  /// isolate waiting for Hive boxes to close.
  static void clearBackgroundWorkerBusy() {
    final owned = _backgroundBusyPort;
    _backgroundBusyPort = null;
    if (owned != null &&
        IsolateNameServer.lookupPortByName(backgroundBusyPortName) ==
            owned.sendPort) {
      IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
    }
    for (final waiter in List<SendPort>.from(_backgroundWaiters)) {
      waiter.send('done');
    }
    _backgroundWaiters.clear();
    owned?.close();
  }

  /// Waits for any currently running headless background worker isolate to
  /// finish closing its Hive boxes before the foreground isolate opens them.
  ///
  /// First probes the registered busy port for an `'ack'` within [ackTimeout];
  /// if no `'ack'` arrives, the background isolate is assumed dead, its stale
  /// mapping is cleared, and startup continues immediately without waiting for
  /// [timeout].
  static Future<void> waitForBackgroundWorkerToFinish({
    Duration ackTimeout = const Duration(milliseconds: 250),
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final busyPort = IsolateNameServer.lookupPortByName(backgroundBusyPortName);
    if (busyPort == null) return;

    final replyPort = ReceivePort();
    final completer = Completer<void>();
    var ackReceived = false;
    Timer? ackTimer;
    Timer? pollTimer;
    Timer? timeoutTimer;

    void finish() {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }

    final sub = replyPort.listen((message) {
      if (message == 'ack') {
        ackReceived = true;
        ackTimer?.cancel();
      } else if (message == 'done') {
        finish();
      }
    });

    try {
      busyPort.send(<Object>['wait', replyPort.sendPort]);

      // Re-check immediately in case the background worker cleared its busy
      // port between lookup and send.
      if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) !=
          busyPort) {
        finish();
      } else {
        ackTimer = Timer(ackTimeout, () {
          if (!ackReceived && !completer.isCompleted) {
            if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) ==
                busyPort) {
              IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
            }
            finish();
          }
        });
        pollTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
          if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) !=
              busyPort) {
            finish();
          }
        });
        timeoutTimer = Timer(timeout, finish);
      }

      await completer.future;
    } catch (_) {
      if (IsolateNameServer.lookupPortByName(backgroundBusyPortName) ==
          busyPort) {
        IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
      }
    } finally {
      ackTimer?.cancel();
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
    IsolateNameServer.removePortNameMapping(foregroundPortName);
    IsolateNameServer.removePortNameMapping(backgroundBusyPortName);
  }
}
