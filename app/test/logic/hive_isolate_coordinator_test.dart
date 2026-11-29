import 'package:flutter_test/flutter_test.dart';
import 'package:nothing_ever_happens/logic/hive_isolate_coordinator.dart';

void main() {
  setUp(() {
    HiveIsolateCoordinator.resetForTesting();
  });

  tearDown(() {
    HiveIsolateCoordinator.resetForTesting();
  });

  test('tracks foreground isolate registration accurately', () {
    expect(HiveIsolateCoordinator.isForegroundIsolateActive(), isFalse);

    HiveIsolateCoordinator.registerForegroundIsolate();
    expect(HiveIsolateCoordinator.isForegroundIsolateActive(), isTrue);

    // Re-registering is idempotent and keeps foreground active.
    HiveIsolateCoordinator.registerForegroundIsolate();
    expect(HiveIsolateCoordinator.isForegroundIsolateActive(), isTrue);

    HiveIsolateCoordinator.unregisterForegroundIsolate();
    expect(HiveIsolateCoordinator.isForegroundIsolateActive(), isFalse);
  });

  test(
    'waitForBackgroundWorkerToFinish returns immediately when no worker is active',
    () async {
      final sw = Stopwatch()..start();
      await HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
        timeout: const Duration(seconds: 2),
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(200));
    },
  );

  test(
    'waitForBackgroundWorkerToFinish wakes promptly when background worker clears busy state',
    () async {
      HiveIsolateCoordinator.markBackgroundWorkerBusy();

      var completed = false;
      final waitFuture = HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
        timeout: const Duration(seconds: 5),
      ).then((_) => completed = true);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(completed, isFalse);

      HiveIsolateCoordinator.clearBackgroundWorkerBusy();
      await waitFuture.timeout(const Duration(milliseconds: 500));
      expect(completed, isTrue);
    },
  );

  test(
    'waitForBackgroundWorkerToFinish respects timeout if background worker hangs',
    () async {
      HiveIsolateCoordinator.markBackgroundWorkerBusy();

      final sw = Stopwatch()..start();
      await HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
        timeout: const Duration(milliseconds: 120),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(100));
      expect(sw.elapsedMilliseconds, lessThan(1000));
    },
  );
}
