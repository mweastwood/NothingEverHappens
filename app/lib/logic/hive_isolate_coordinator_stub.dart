/// Web/stub implementation of [HiveIsolateCoordinator].
///
/// Web builds do not run WorkManager background Dart isolates, so all
/// cross-isolate coordination methods are no-ops.
class HiveIsolateCoordinator {
  HiveIsolateCoordinator._();

  static void registerForegroundIsolate() {}

  static void unregisterForegroundIsolate() {}

  static bool isForegroundIsolateActive() => false;

  static void markBackgroundWorkerBusy() {}

  static void clearBackgroundWorkerBusy() {}

  static Future<void> waitForBackgroundWorkerToFinish({
    Duration timeout = const Duration(seconds: 5),
  }) async {}

  static void resetForTesting() {}
}
