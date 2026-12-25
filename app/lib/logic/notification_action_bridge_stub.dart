/// Web/stub implementation of [NotificationActionBridge].
///
/// Web builds do not run headless background Dart isolates for notification
/// actions, so cross-isolate forwarding is a no-op.
class NotificationActionBridge {
  NotificationActionBridge._();

  static const String actionPortName =
      'nothing_ever_happens_notification_action_port';

  static void registerForegroundHandler(
    Future<bool> Function(String? actionId, String? payload, String? input)
    handler,
  ) {}

  static void unregisterForegroundHandler() {}

  static Future<bool> tryForwardToForeground({
    String? actionId,
    String? payload,
    String? input,
    Duration ackTimeout = const Duration(milliseconds: 500),
    Duration completionTimeout = const Duration(seconds: 15),
  }) async => false;

  static void resetForTesting() {}
}
