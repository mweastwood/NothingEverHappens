import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';

import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/notification_action_bridge.dart';
import 'package:nothing_ever_happens/logic/notification_action_handler.dart';
import 'package:nothing_ever_happens/logic/notification_service.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';

import '../screens/home_screen_test.mocks.dart';

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  group('NotificationActionPayload', () {
    test('round-trips JSON cleanly and rejects malformed payloads', () {
      const payload = NotificationActionPayload(
        scheduleId: 'S-1',
        instanceId: 'I-1',
        title: 'Water Plants',
        scheduledDate: monday,
      );
      final encoded = payload.toJsonString();
      final decoded = NotificationActionPayload.tryParse(encoded);

      expect(decoded, isNotNull);
      expect(decoded!.scheduleId, equals('S-1'));
      expect(decoded.instanceId, equals('I-1'));
      expect(decoded.title, equals('Water Plants'));
      expect(decoded.scheduledDate, equals(monday));

      expect(NotificationActionPayload.tryParse(null), isNull);
      expect(NotificationActionPayload.tryParse(''), isNull);
      expect(NotificationActionPayload.tryParse('not json'), isNull);
      expect(NotificationActionPayload.tryParse('{}'), isNull);
    });
  });

  group('NotificationActionProcessor', () {
    late MockTaskRepository mockRepo;
    late LoggingNotificationService notificationService;

    setUp(() {
      mockRepo = MockTaskRepository();
      notificationService = LoggingNotificationService();
      when(mockRepo.completeTaskInstance(any)).thenAnswer((_) async => null);
      when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
      when(mockRepo.getTasks()).thenAnswer((_) => Stream.value(const []));
      when(mockRepo.getInstances()).thenAnswer((_) => Stream.value(const []));
    });

    test(
      'action_done completes target pending instance by instanceId',
      () async {
        final inst = TaskInstance(
          id: 'I-1',
          scheduleId: 'S-1',
          ruleId: 'R-1',
          title: 'Take Vitamins',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 12, minute: 0),
        );
        when(mockRepo.getInstances()).thenAnswer((_) => Stream.value([inst]));

        final payload = const NotificationActionPayload(
          scheduleId: 'S-1',
          instanceId: 'I-1',
          title: 'Take Vitamins',
          scheduledDate: monday,
        ).toJsonString();

        final handled = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.done,
          payloadJson: payload,
          repository: mockRepo,
          notificationService: notificationService,
        );

        expect(handled, isTrue);
        verify(mockRepo.completeTaskInstance('I-1')).called(1);
      },
    );

    test(
      'action_done falls back to scheduleId + scheduledDate when instanceId is omitted',
      () async {
        final inst = TaskInstance(
          id: 'I-2',
          scheduleId: 'S-2',
          ruleId: 'R-2',
          title: 'Walk Dog',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 17, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
        );
        when(mockRepo.getInstances()).thenAnswer((_) => Stream.value([inst]));

        final payload = const NotificationActionPayload(
          scheduleId: 'S-2',
          title: 'Walk Dog',
          scheduledDate: monday,
        ).toJsonString();

        final handled = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.done,
          payloadJson: payload,
          repository: mockRepo,
        );

        expect(handled, isTrue);
        verify(mockRepo.completeTaskInstance('I-2')).called(1);
      },
    );

    test(
      'action_snooze_15m shifts plannedStartMinute by +15m and schedules snoozed reminder',
      () async {
        final inst = TaskInstance(
          id: 'I-3',
          scheduleId: 'S-3',
          ruleId: 'R-3',
          title: 'Prepare Dinner',
          description: 'Pasta night',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 17, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
          plannedStartMinute: 17 * 60 + 30,
          plannedEndMinute: 18 * 60 + 15,
        );
        final sched = TaskSchedule(
          id: 'S-3',
          title: 'Prepare Dinner',
          description: 'Pasta night',
          estimatedDuration: const Duration(minutes: 45),
          schedules: [
            OneOffSchedule(
              id: 'R-3',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 17, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 20, minute: 0),
            ),
          ],
        );
        when(mockRepo.getInstances()).thenAnswer((_) => Stream.value([inst]));
        when(mockRepo.getTasks()).thenAnswer((_) => Stream.value([sched]));

        final payload = const NotificationActionPayload(
          scheduleId: 'S-3',
          instanceId: 'I-3',
          title: 'Prepare Dinner',
          scheduledDate: monday,
        ).toJsonString();

        final handled = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.snooze15m,
          payloadJson: payload,
          repository: mockRepo,
          notificationService: notificationService,
          userId: 'uid_1',
          now: DateTime(2026, 12, 28, 17, 30),
        );

        expect(handled, isTrue);
        final saved =
            verify(mockRepo.saveTaskInstance(captureAny)).captured.single
                as TaskInstance;
        expect(saved.plannedStartMinute, equals(17 * 60 + 45));
        expect(saved.plannedEndMinute, equals(18 * 60 + 30));

        expect(notificationService.snoozedNotifications, hasLength(1));
        final snooze = notificationService.snoozedNotifications.first;
        expect(snooze.scheduleId, equals('S-3'));
        expect(snooze.instanceId, equals('I-3'));
        expect(snooze.delay, equals(const Duration(minutes: 15)));
      },
    );

    test(
      'action_running_behind emits RunningBehindTrigger with +30m default and source title',
      () async {
        RunningBehindTrigger? received;
        final payload = const NotificationActionPayload(
          scheduleId: 'S-4',
          instanceId: 'I-4',
          title: 'Fold Laundry',
          scheduledDate: monday,
        ).toJsonString();

        final handled = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.runningBehind,
          payloadJson: payload,
          now: DateTime(2026, 12, 28, 18, 0),
          onOpenRunningBehind: (t) => received = t,
        );

        expect(handled, isTrue);
        expect(received, isNotNull);
        expect(received!.initialDelayMinutes, equals(30));
        expect(received!.sourceTaskTitle, equals('Fold Laundry'));
      },
    );
  });

  group('NotificationActionBridge', () {
    tearDown(NotificationActionBridge.resetForTesting);

    test(
      'forwards action to registered foreground handler and returns false when unregistered',
      () async {
        NotificationActionBridge.resetForTesting();
        expect(
          await NotificationActionBridge.tryForwardToForeground(
            actionId: NotificationActionIds.done,
            payload: '{}',
          ),
          isFalse,
        );

        String? capturedAction;
        String? capturedPayload;
        NotificationActionBridge.registerForegroundHandler((
          actionId,
          payload,
          input,
        ) async {
          capturedAction = actionId;
          capturedPayload = payload;
          return true;
        });

        final forwarded = await NotificationActionBridge.tryForwardToForeground(
          actionId: NotificationActionIds.done,
          payload: '{"scheduleId":"S-1"}',
        );

        expect(forwarded, isTrue);
        expect(capturedAction, equals(NotificationActionIds.done));
        expect(capturedPayload, equals('{"scheduleId":"S-1"}'));

        NotificationActionBridge.unregisterForegroundHandler();
        expect(
          await NotificationActionBridge.tryForwardToForeground(
            actionId: NotificationActionIds.done,
            payload: '{}',
          ),
          isFalse,
        );
      },
    );

    test(
      'B2: slow foreground handler sends immediate ack and keeps port registered without evicting it',
      () async {
        NotificationActionBridge.resetForTesting();
        final releaseHandler = Completer<void>();
        var callCount = 0;

        NotificationActionBridge.registerForegroundHandler((
          actionId,
          payload,
          input,
        ) async {
          callCount++;
          await releaseHandler.future;
          return true;
        });

        // completionTimeout is intentionally shorter than handler work, while
        // ack arrives immediately -> must return true and NOT evict the port!
        final forwarded = await NotificationActionBridge.tryForwardToForeground(
          actionId: NotificationActionIds.done,
          payload: '{"scheduleId":"S-slow"}',
          ackTimeout: const Duration(milliseconds: 250),
          completionTimeout: const Duration(milliseconds: 50),
        );

        expect(forwarded, isTrue);
        expect(callCount, equals(1));
        expect(
          IsolateNameServer.lookupPortByName(
            NotificationActionBridge.actionPortName,
          ),
          isNotNull,
        );

        releaseHandler.complete();
      },
    );

    test(
      'B2: evicts dead/unresponsive port mapping when no ack arrives within ackTimeout',
      () async {
        NotificationActionBridge.resetForTesting();
        final deadPort = ReceivePort();
        IsolateNameServer.registerPortWithName(
          deadPort.sendPort,
          NotificationActionBridge.actionPortName,
        );
        deadPort.close();

        final forwarded = await NotificationActionBridge.tryForwardToForeground(
          actionId: NotificationActionIds.done,
          payload: '{}',
          ackTimeout: const Duration(milliseconds: 40),
        );

        expect(forwarded, isFalse);
        expect(
          IsolateNameServer.lookupPortByName(
            NotificationActionBridge.actionPortName,
          ),
          isNull,
        );
      },
    );
  });

  group('M4 & midnight snooze edge cases', () {
    late MockTaskRepository mockRepo;
    late LoggingNotificationService notificationService;

    setUp(() {
      mockRepo = MockTaskRepository();
      notificationService = LoggingNotificationService();
      when(mockRepo.completeTaskInstance(any)).thenAnswer((_) async => null);
      when(mockRepo.saveTaskInstance(any)).thenAnswer((_) async {});
      when(mockRepo.getInstances()).thenAnswer((_) => Stream.value(const []));
    });

    test(
      'M4: action_done on family task cancels local notifications and scheduleLookup avoids repository.getTasks()',
      () async {
        final familyInst = TaskInstance(
          id: 'I-fam-1',
          scheduleId: 'S-fam-1',
          ruleId: 'R-fam-1',
          title: 'Take Out Trash',
          description: '',
          isFamily: true,
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 18, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 21, minute: 0),
        );
        final familySched = TaskSchedule(
          id: 'S-fam-1',
          title: 'Take Out Trash',
          description: '',
          isFamily: true,
          schedules: [
            OneOffSchedule(
              id: 'R-fam-1',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 18, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 21, minute: 0),
            ),
          ],
        );
        await notificationService.scheduleNotifications(familySched);
        expect(
          notificationService.scheduledTasks.containsKey('S-fam-1'),
          isTrue,
        );

        when(
          mockRepo.getInstances(),
        ).thenAnswer((_) => Stream.value([familyInst]));

        final handled = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.done,
          payloadJson: const NotificationActionPayload(
            scheduleId: 'S-fam-1',
            instanceId: 'I-fam-1',
            title: 'Take Out Trash',
            scheduledDate: monday,
          ).toJsonString(),
          repository: mockRepo,
          notificationService: notificationService,
          scheduleLookup: (_) => familySched,
        );

        expect(handled, isTrue);
        verify(mockRepo.completeTaskInstance('I-fam-1')).called(1);
        verifyNever(mockRepo.getTasks());
        expect(
          notificationService.scheduledTasks.containsKey('S-fam-1'),
          isFalse,
        );
      },
    );

    test(
      'action_snooze_15m crossing midnight schedules +15m alarm without shifting yesterday instance to 00:05',
      () async {
        final inst = TaskInstance(
          id: 'I-late',
          scheduleId: 'S-late',
          ruleId: 'R-late',
          title: 'Lock Doors',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 22, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 23, minute: 59),
          plannedStartMinute: 23 * 60 + 45,
          plannedEndMinute: 24 * 60,
        );
        when(mockRepo.getInstances()).thenAnswer((_) => Stream.value([inst]));

        final handled = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.snooze15m,
          payloadJson: const NotificationActionPayload(
            scheduleId: 'S-late',
            instanceId: 'I-late',
            title: 'Lock Doors',
            scheduledDate: monday,
          ).toJsonString(),
          repository: mockRepo,
          notificationService: notificationService,
          scheduleLookup: (_) => null,
          now: DateTime(
            2026,
            12,
            28,
            23,
            50,
          ), // +15m crosses into Dec 29 00:05!
        );

        expect(handled, isTrue);
        verifyNever(mockRepo.saveTaskInstance(any));
        expect(notificationService.snoozedNotifications, hasLength(1));
        expect(
          notificationService.snoozedNotifications.first.delay,
          equals(const Duration(minutes: 15)),
        );
      },
    );
  });
}
