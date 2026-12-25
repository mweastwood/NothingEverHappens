import 'dart:convert';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:nothing_ever_happens/logic/app_clock.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/fcm_push_service.dart';
import 'package:nothing_ever_happens/logic/notification_action_handler.dart';
import 'package:nothing_ever_happens/logic/notification_service.dart';
import 'package:nothing_ever_happens/logic/partner_help_client.dart';
import 'package:nothing_ever_happens/logic/partner_help_repository.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';

class _FakeUser extends Fake implements User {
  @override
  String get uid => 'user-b';

  @override
  Future<String?> getIdToken([bool forceRefresh = false]) async => 'id-tok';
}

class _FakeAuth extends Fake implements FirebaseAuth {
  final User _user;
  _FakeAuth(this._user);

  @override
  User? get currentUser => _user;
}

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  setUp(() {
    AppClock.setMockTime(DateTime(2026, 12, 28, 10, 0));
  });

  tearDown(AppClock.reset);

  group('FcmPushService', () {
    test(
      'saveDeviceToken persists token under users/{uid}/devices/{deviceId} and removeDeviceToken deletes it',
      () async {
        final firestore = FakeFirebaseFirestore();
        final service = FcmPushService(
          firestore: firestore,
          userId: 'user-a',
          resolveDeviceId: () => 'dev-123',
          isWeb: false,
        );

        await service.saveDeviceToken('fcm-token-xyz');

        final saved = await firestore
            .collection('users')
            .doc('user-a')
            .collection('devices')
            .doc('dev-123')
            .get();
        expect(saved.exists, isTrue);
        expect(saved.data()?['fcmToken'], equals('fcm-token-xyz'));
        expect(saved.data()?['updatedAt'], isA<String>());

        await service.removeDeviceToken();

        final afterRemove = await firestore
            .collection('users')
            .doc('user-a')
            .collection('devices')
            .doc('dev-123')
            .get();
        expect(afterRemove.exists, isFalse);

        // Once removed on sign-out, subsequent saveDeviceToken calls are ignored.
        await service.saveDeviceToken('fcm-token-late');
        final afterLateWrite = await firestore
            .collection('users')
            .doc('user-a')
            .collection('devices')
            .doc('dev-123')
            .get();
        expect(afterLateWrite.exists, isFalse);

        service.dispose();
      },
    );

    test(
      'handleIncomingMessageData routes partner_help_request and partner_help_response to NotificationService',
      () async {
        final notifService = LoggingNotificationService();

        final shownReq = await FcmPushService.handleIncomingMessageData({
          'type': 'partner_help_request',
          'requestId': 'H-1',
          'familyId': 'fam-1',
          'title': 'Alex asked for help',
          'body': 'Pick up groceries — Stuck in traffic',
          'taskTitle': 'Pick up groceries',
          'requestedByName': 'Alex',
          'note': 'Stuck in traffic',
        }, notificationService: notifService);

        expect(shownReq, isTrue);
        expect(notifService.shownPartnerHelpRequests, hasLength(1));
        final shown = notifService.shownPartnerHelpRequests.first;
        expect(shown.requestId, equals('H-1'));
        expect(shown.familyId, equals('fam-1'));
        expect(shown.taskTitle, equals('Pick up groceries'));
        expect(shown.note, equals('Stuck in traffic'));

        final shownResp = await FcmPushService.handleIncomingMessageData({
          'type': 'partner_help_response',
          'requestId': 'H-1',
          'title': 'Sarah accepted!',
          'body': 'Sarah took over Pick up groceries',
        }, notificationService: notifService);

        expect(shownResp, isTrue);
        expect(notifService.shownPartnerHelpStatuses, hasLength(1));
        expect(
          notifService.shownPartnerHelpStatuses.first.title,
          equals('Sarah accepted!'),
        );

        // Malformed help request missing familyId is ignored.
        final ignored = await FcmPushService.handleIncomingMessageData({
          'type': 'partner_help_request',
          'requestId': 'H-2',
        }, notificationService: notifService);
        expect(ignored, isFalse);
      },
    );
  });

  group('PartnerHelpNotificationPayload & NotificationActionProcessor', () {
    test('round-trips JSON cleanly and rejects malformed payloads', () {
      const payload = PartnerHelpNotificationPayload(
        requestId: 'H-99',
        familyId: 'fam-1',
        taskTitle: 'Walk Dog',
        requestedByName: 'Alex',
        note: 'Running late',
      );
      final parsed = PartnerHelpNotificationPayload.tryParse(
        payload.toJsonString(),
      );
      expect(parsed, isNotNull);
      expect(parsed!.requestId, equals('H-99'));
      expect(parsed.familyId, equals('fam-1'));
      expect(parsed.taskTitle, equals('Walk Dog'));
      expect(parsed.requestedByName, equals('Alex'));
      expect(parsed.note, equals('Running late'));

      expect(PartnerHelpNotificationPayload.tryParse(null), isNull);
      expect(PartnerHelpNotificationPayload.tryParse('{}'), isNull);
      expect(
        PartnerHelpNotificationPayload.tryParse('{"requestId":"H-1"}'),
        isNull,
      );
    });

    test(
      'helpAccept and helpDecline call PartnerHelpClient.respondPartnerHelp',
      () async {
        final actionsReceived = <Map<String, dynamic>>[];
        final client = PartnerHelpClient(
          baseUrl: 'https://example.test',
          auth: _FakeAuth(_FakeUser()),
          httpClient: MockClient((request) async {
            actionsReceived.add(
              jsonDecode(request.body) as Map<String, dynamic>,
            );
            return http.Response(jsonEncode({'success': true}), 200);
          }),
        );

        final payload = const PartnerHelpNotificationPayload(
          requestId: 'H-42',
          familyId: 'fam-7',
          taskTitle: 'Fold Laundry',
        ).toJsonString();

        final accepted = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.helpAccept,
          payloadJson: payload,
          partnerHelpClient: client,
        );
        expect(accepted, isTrue);

        final declined = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.helpDecline,
          payloadJson: payload,
          partnerHelpClient: client,
        );
        expect(declined, isTrue);

        expect(actionsReceived, hasLength(2));
        expect(actionsReceived[0]['action'], equals('accept'));
        expect(actionsReceived[0]['requestId'], equals('H-42'));
        expect(actionsReceived[0]['familyId'], equals('fam-7'));
        expect(actionsReceived[1]['action'], equals('decline'));

        client.dispose();
      },
    );

    test(
      'M5: posts localized fallback notification when helpAccept fails',
      () async {
        final failingClient = PartnerHelpClient(
          baseUrl: 'https://example.test',
          auth: _FakeAuth(_FakeUser()),
          httpClient: MockClient(
            (_) async =>
                http.Response(jsonEncode({'error': 'Already resolved'}), 409),
          ),
        );
        final notifService = LoggingNotificationService();
        final payload = const PartnerHelpNotificationPayload(
          requestId: 'H-fail',
          familyId: 'fam-7',
          taskTitle: 'Fold Laundry',
        ).toJsonString();

        final ok = await NotificationActionProcessor.handleAction(
          actionId: NotificationActionIds.helpAccept,
          payloadJson: payload,
          partnerHelpClient: failingClient,
          notificationService: notifService,
        );

        expect(ok, isFalse);
        expect(notifService.shownPartnerHelpStatuses, hasLength(1));
        expect(
          notifService.shownPartnerHelpStatuses.first.requestId,
          equals('H-fail_err'),
        );
        expect(
          notifService.shownPartnerHelpStatuses.first.title,
          equals("Couldn't send response"),
        );

        failingClient.dispose();
      },
    );
  });

  group('PartnerHelpRepository', () {
    test(
      'streams family help requests sorted newest first and computes partner availability from agile settings',
      () async {
        final firestore = FakeFirebaseFirestore();
        final repo = PartnerHelpRepository(firestore: firestore);

        await firestore
            .collection('families')
            .doc('fam-1')
            .collection('helpRequests')
            .doc('H-old')
            .set({
              'familyId': 'fam-1',
              'instanceId': 'I-1',
              'scheduleId': 'S-1',
              'taskTitle': 'Old Task',
              'scheduledDate': '2026-12-28',
              'isFamilyTask': true,
              'requestedByUserId': 'user-a',
              'requestedByName': 'Alex',
              'targetUserId': 'user-b',
              'targetUserName': 'Sarah',
              'reason': 'overbooked',
              'status': 'pending',
              'createdAt': '2026-12-28T08:00:00.000Z',
            });

        await firestore
            .collection('families')
            .doc('fam-1')
            .collection('helpRequests')
            .doc('H-new')
            .set({
              'familyId': 'fam-1',
              'instanceId': 'I-2',
              'scheduleId': 'S-2',
              'taskTitle': 'New Task',
              'scheduledDate': '2026-12-28',
              'isFamilyTask': false,
              'requestedByUserId': 'user-a',
              'requestedByName': 'Alex',
              'targetUserId': 'user-b',
              'targetUserName': 'Sarah',
              'reason': 'running_behind',
              'status': 'pending',
              'createdAt': '2026-12-28T09:30:00.000Z',
            });

        final streamed = await repo.watchFamilyHelpRequests('fam-1').first;
        expect(streamed.map((r) => r.id).toList(), equals(['H-new', 'H-old']));

        // Save partner settings with Work 09:00-17:00 and Sleep 22:00-07:00
        const partnerSettings = UserSettings(
          hoursAvailable: 6.0,
          planningBufferRatio: 0.0,
          timeBlocks: [
            DailyTimeBlock(
              id: 'sleep',
              label: 'Sleep',
              category: TimeBlockCategory.sleep,
              startMinute: 22 * 60,
              endMinute: 7 * 60,
            ),
            DailyTimeBlock(
              id: 'work',
              label: 'Work',
              category: TimeBlockCategory.work,
              daysOfWeek: DailyTimeBlock.weekdays,
              startMinute: 9 * 60,
              endMinute: 17 * 60,
            ),
          ],
        );
        await firestore
            .collection('users')
            .doc('user-b')
            .collection('settings')
            .doc('agile')
            .set(partnerSettings.toJson());

        final availability = await repo.getPartnerAvailability(
          partnerUserId: 'user-b',
          day: monday,
          nowMinuteOfDay: 10 * 60,
        );
        expect(availability, isNotNull);
        expect(availability!.hasTimeBlocks, isTrue);
        expect(availability.isCurrentlyBusy, isTrue);
        expect(availability.currentBlockLabel, equals('Work'));
        expect(availability.nextFreeStartMinute, equals(17 * 60));
        expect(availability.remainingOpenMinutes, equals(5 * 60));
      },
    );
  });
}
