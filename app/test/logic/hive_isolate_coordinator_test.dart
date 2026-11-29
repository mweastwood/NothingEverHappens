import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_test/flutter_test.dart';
import 'package:nothing_ever_happens/logic/hive_isolate_coordinator.dart';

Future<void> _workerIsolateEntry(SendPort mainPort) async {
  final commandPort = ReceivePort();
  mainPort.send(commandPort.sendPort);

  await for (final message in commandPort) {
    if (message is! List || message.length < 2) continue;
    final command = message[0] as String;
    final replyTo = message[1] as SendPort;

    switch (command) {
      case 'isForegroundActive':
        final active = await HiveIsolateCoordinator.isForegroundIsolateActive(
          pingTimeout: const Duration(milliseconds: 200),
        );
        replyTo.send(active);
      case 'tryAcquireBusy':
        var foregroundNotified = false;
        final acquired =
            await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
              onForegroundRequested: () {
                foregroundNotified = true;
                // Simulate background worker closing Hive immediately upon
                // foreground startup request.
                HiveIsolateCoordinator.clearBackgroundWorkerBusy();
              },
              pingTimeout: const Duration(milliseconds: 200),
            );
        replyTo.send(<Object>[acquired, foregroundNotified]);
      case 'clearBusy':
        HiveIsolateCoordinator.clearBackgroundWorkerBusy();
        replyTo.send(true);
      case 'exit':
        commandPort.close();
        replyTo.send(true);
        return;
    }
  }
}

Future<dynamic> _sendCommand(SendPort workerPort, String command) async {
  final reply = ReceivePort();
  try {
    workerPort.send(<Object>[command, reply.sendPort]);
    return await reply.first.timeout(const Duration(seconds: 3));
  } finally {
    reply.close();
  }
}

void main() {
  setUp(() {
    HiveIsolateCoordinator.resetForTesting();
  });

  tearDown(() {
    HiveIsolateCoordinator.resetForTesting();
  });

  test('tracks foreground isolate registration accurately', () async {
    expect(await HiveIsolateCoordinator.isForegroundIsolateActive(), isFalse);

    HiveIsolateCoordinator.registerForegroundIsolate();
    expect(await HiveIsolateCoordinator.isForegroundIsolateActive(), isTrue);

    // Re-registering is idempotent and keeps foreground active without dropping
    // the port mapping.
    final beforePort = IsolateNameServer.lookupPortByName(
      HiveIsolateCoordinator.foregroundPortName,
    );
    HiveIsolateCoordinator.registerForegroundIsolate();
    final afterPort = IsolateNameServer.lookupPortByName(
      HiveIsolateCoordinator.foregroundPortName,
    );
    expect(afterPort, equals(beforePort));
    expect(await HiveIsolateCoordinator.isForegroundIsolateActive(), isTrue);

    HiveIsolateCoordinator.unregisterForegroundIsolate();
    expect(await HiveIsolateCoordinator.isForegroundIsolateActive(), isFalse);
  });

  test(
    'evicts stale foreground IsolateNameServer port when owning isolate/engine died',
    () async {
      // Simulate Android destroying MainActivity / FlutterEngine without
      // calling unregisterForegroundIsolate(): port stays registered in C++
      // IsolateNameServer, but its ReceivePort is closed and never replies.
      final deadPort = ReceivePort();
      IsolateNameServer.registerPortWithName(
        deadPort.sendPort,
        HiveIsolateCoordinator.foregroundPortName,
      );
      deadPort.close();

      final active = await HiveIsolateCoordinator.isForegroundIsolateActive(
        pingTimeout: const Duration(milliseconds: 60),
      );

      expect(active, isFalse);
      expect(
        IsolateNameServer.lookupPortByName(
          HiveIsolateCoordinator.foregroundPortName,
        ),
        isNull,
      );
    },
  );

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
    'waitForBackgroundWorkerToFinish evicts dead background busy port promptly without waiting for full timeout',
    () async {
      final deadBusyPort = ReceivePort();
      IsolateNameServer.registerPortWithName(
        deadBusyPort.sendPort,
        HiveIsolateCoordinator.backgroundBusyPortName,
      );
      deadBusyPort.close();

      final sw = Stopwatch()..start();
      await HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
        ackTimeout: const Duration(milliseconds: 60),
        timeout: const Duration(seconds: 5),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(
        IsolateNameServer.lookupPortByName(
          HiveIsolateCoordinator.backgroundBusyPortName,
        ),
        isNull,
      );
    },
  );

  test(
    'waitForBackgroundWorkerToFinish notifies worker and wakes promptly on clear',
    () async {
      var foregroundRequested = false;
      final acquired =
          await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
            onForegroundRequested: () => foregroundRequested = true,
          );
      expect(acquired, isTrue);

      var completed = false;
      final waitFuture = HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
        timeout: const Duration(seconds: 5),
      ).then((_) => completed = true);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(foregroundRequested, isTrue);
      expect(completed, isFalse);

      HiveIsolateCoordinator.clearBackgroundWorkerBusy();
      await waitFuture.timeout(const Duration(milliseconds: 500));
      expect(completed, isTrue);
    },
  );

  test(
    'waitForBackgroundWorkerToFinish respects timeout if live background worker hangs after ack',
    () async {
      final acquired =
          await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy();
      expect(acquired, isTrue);

      final sw = Stopwatch()..start();
      await HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
        ackTimeout: const Duration(milliseconds: 50),
        timeout: const Duration(milliseconds: 140),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(110));
      expect(sw.elapsedMilliseconds, lessThan(1000));
    },
  );

  test(
    'tryAcquireBackgroundWorkerBusy rejects overlapping live worker and evicts dead worker',
    () async {
      // 1. Live worker already registered -> second acquire returns false.
      expect(
        await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(),
        isTrue,
      );
      expect(
        await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
          pingTimeout: const Duration(milliseconds: 60),
        ),
        isFalse,
      );
      HiveIsolateCoordinator.clearBackgroundWorkerBusy();

      // 2. Stale dead port registered -> evicts and acquires atomically.
      final deadBusyPort = ReceivePort();
      IsolateNameServer.registerPortWithName(
        deadBusyPort.sendPort,
        HiveIsolateCoordinator.backgroundBusyPortName,
      );
      deadBusyPort.close();

      expect(
        await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
          pingTimeout: const Duration(milliseconds: 60),
        ),
        isTrue,
      );
    },
  );

  test(
    'coordinates live foreground ping and background handoff across real Dart isolates',
    () async {
      final handshake = ReceivePort();
      final isolate = await Isolate.spawn(
        _workerIsolateEntry,
        handshake.sendPort,
      );
      final workerPort =
          await handshake.first.timeout(const Duration(seconds: 3)) as SendPort;
      handshake.close();

      try {
        // 1. Foreground registered in main isolate -> worker sees active = true.
        HiveIsolateCoordinator.registerForegroundIsolate();
        expect(await _sendCommand(workerPort, 'isForegroundActive'), isTrue);

        // 2. Foreground unregisters -> worker sees active = false.
        HiveIsolateCoordinator.unregisterForegroundIsolate();
        expect(await _sendCommand(workerPort, 'isForegroundActive'), isFalse);

        // 3. Worker acquires busy lock -> overlapping acquire from main fails.
        final acquireResult =
            await _sendCommand(workerPort, 'tryAcquireBusy') as List<dynamic>;
        expect(acquireResult[0], isTrue);
        expect(
          await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
            pingTimeout: const Duration(milliseconds: 100),
          ),
          isFalse,
        );

        // 4. Foreground waits -> worker's onForegroundRequested clears busy
        //    lock and wakes foreground cleanly.
        final sw = Stopwatch()..start();
        await HiveIsolateCoordinator.waitForBackgroundWorkerToFinish(
          ackTimeout: const Duration(milliseconds: 250),
          timeout: const Duration(seconds: 3),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(1000));
        expect(
          IsolateNameServer.lookupPortByName(
            HiveIsolateCoordinator.backgroundBusyPortName,
          ),
          isNull,
        );
      } finally {
        await _sendCommand(workerPort, 'exit');
        isolate.kill(priority: Isolate.immediate);
      }
    },
  );
}
