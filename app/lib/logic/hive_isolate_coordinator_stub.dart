/// Web/stub implementation of [HiveIsolateCoordinator].
///
/// Web builds do not run WorkManager background Dart isolates, so all
/// cross-isolate coordination methods are no-ops.
class HiveIsolateCoordinator {
  HiveIsolateCoordinator._();

  static const String foregroundPortName =
      'nothing_ever_happens_foreground_isolate';

  static const String backgroundBusyPortName =
      'nothing_ever_happens_background_hive_busy';

  static void registerForegroundIsolate() {}

  static void unregisterForegroundIsolate() {}

  static Future<bool> isForegroundIsolateActive({
    Duration pingTimeout = const Duration(milliseconds: 250),
  }) async => false;

  static Future<bool> tryAcquireBackgroundWorkerBusy({
    void Function()? onForegroundRequested,
    Duration pingTimeout = const Duration(milliseconds: 250),
  }) async => true;

  static void clearBackgroundWorkerBusy() {}

  static Future<void> waitForBackgroundWorkerToFinish({
    Duration ackTimeout = const Duration(milliseconds: 250),
    Duration timeout = const Duration(seconds: 5),
  }) async {}

  static void resetForTesting() {}
}
