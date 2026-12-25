import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Routes headless Android notification action callbacks (e.g. "Done" or
/// "Snooze 15m" tapped from the notification shade or a Wear OS watch) to the
/// live foreground Flutter UI isolate whenever it is running in this process.
///
/// Uses a two-phase `'ack'` + completion handshake matching
/// [HiveIsolateCoordinator]:
/// 1. The foreground isolate immediately replies `'ack'` upon receiving the
///    message, proving it is alive and owns execution.
/// 2. Only if no `'ack'` arrives within [ackTimeout] is the port considered
///    stale and evicted from [IsolateNameServer].
/// 3. Once `'ack'` arrives, the background isolate waits up to
///    [completionTimeout] for `'handled'`/`'ignored'`/`'error'` and NEVER
///    evicts the live foreground port or opens Hive concurrently.
class NotificationActionBridge {
  NotificationActionBridge._();

  @visibleForTesting
  static const String actionPortName =
      'nothing_ever_happens_notification_action_port';

  static ReceivePort? _foregroundPort;

  /// Registers [handler] on the foreground isolate to handle forwarded
  /// background notification action requests.
  static void registerForegroundHandler(
    Future<bool> Function(String? actionId, String? payload, String? input)
    handler,
  ) {
    unregisterForegroundHandler();
    final port = ReceivePort();
    _foregroundPort = port;
    port.listen((message) async {
      if (message is! List || message.length != 4 || message[3] is! SendPort) {
        return;
      }
      final actionId = message[0] as String?;
      final payload = message[1] as String?;
      final input = message[2] as String?;
      final replyPort = message[3] as SendPort;

      // Immediately acknowledge receipt before awaiting potentially slow I/O so
      // the background isolate never evicts a live foreground port mapping.
      replyPort.send('ack');

      try {
        final handled = await handler(actionId, payload, input);
        replyPort.send(handled ? 'handled' : 'ignored');
      } catch (_) {
        replyPort.send('error');
      }
    });
    IsolateNameServer.removePortNameMapping(actionPortName);
    IsolateNameServer.registerPortWithName(port.sendPort, actionPortName);
  }

  /// Unregisters the foreground notification action handler.
  static void unregisterForegroundHandler() {
    final owned = _foregroundPort;
    _foregroundPort = null;
    if (owned != null &&
        IsolateNameServer.lookupPortByName(actionPortName) == owned.sendPort) {
      IsolateNameServer.removePortNameMapping(actionPortName);
    }
    owned?.close();
  }

  /// Attempts to forward a notification action to a live foreground isolate.
  ///
  /// Returns `true` if a live foreground isolate acknowledged (`'ack'`) and
  /// took ownership of the action, or `false` if no live foreground handler is
  /// registered (in which case the caller may safely execute in a coordinated
  /// cold-background isolate).
  static Future<bool> tryForwardToForeground({
    String? actionId,
    String? payload,
    String? input,
    Duration ackTimeout = const Duration(milliseconds: 500),
    Duration completionTimeout = const Duration(seconds: 15),
  }) async {
    final port = IsolateNameServer.lookupPortByName(actionPortName);
    if (port == null) return false;

    final replyPort = ReceivePort();
    final completer = Completer<bool>();
    var ackReceived = false;
    Timer? ackTimer;
    Timer? completionTimer;

    void finish(bool value) {
      if (!completer.isCompleted) {
        completer.complete(value);
      }
    }

    final sub = replyPort.listen((message) {
      if (message == 'ack') {
        ackReceived = true;
        ackTimer?.cancel();
        completionTimer ??= Timer(completionTimeout, () => finish(true));
      } else if (message == 'handled' ||
          message == 'ignored' ||
          message == 'error') {
        finish(true);
      }
    });

    try {
      port.send(<Object?>[actionId, payload, input, replyPort.sendPort]);
      ackTimer = Timer(ackTimeout, () {
        if (!ackReceived && !completer.isCompleted) {
          if (IsolateNameServer.lookupPortByName(actionPortName) == port) {
            IsolateNameServer.removePortNameMapping(actionPortName);
          }
          finish(false);
        }
      });
      return await completer.future;
    } catch (_) {
      if (!ackReceived &&
          IsolateNameServer.lookupPortByName(actionPortName) == port) {
        IsolateNameServer.removePortNameMapping(actionPortName);
      }
      return ackReceived;
    } finally {
      ackTimer?.cancel();
      completionTimer?.cancel();
      await sub.cancel();
      replyPort.close();
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    unregisterForegroundHandler();
    IsolateNameServer.removePortNameMapping(actionPortName);
  }
}
