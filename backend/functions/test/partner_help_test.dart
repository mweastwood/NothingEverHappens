import 'package:core/core.dart';
import 'package:functions/src/handlers/partner_help.dart';
import 'package:functions/src/interop/abstract_admin.dart';
import 'package:functions/src/interop/firebase_functions.dart';
import 'package:functions/src/services/partner_help_service.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

class _TestHttpRequest implements HttpRequest {
  @override
  final String method;
  @override
  String get path => '/';
  @override
  String get originalUrl => '/';
  @override
  final Map<String, dynamic> headers;
  @override
  Map<String, dynamic> get query => const {};
  @override
  final dynamic body;

  _TestHttpRequest({
    this.method = 'POST',
    this.headers = const {},
    this.body,
  });
}

class _TestHttpResponse implements HttpResponse {
  int statusCode = 200;
  dynamic jsonBody;

  @override
  HttpResponse status(int code) {
    statusCode = code;
    return this;
  }

  @override
  HttpResponse setHeader(String name, String value) => this;

  @override
  void json(dynamic data) {
    jsonBody = data;
  }

  @override
  void send(dynamic data) {
    jsonBody = data;
  }

  @override
  void redirect(int code, String url) {
    statusCode = code;
    jsonBody = url;
  }
}

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);
  final fixedNow = DateTime.utc(2026, 12, 28, 17, 0);

  late MockFirestoreDatabase db;
  late MockAuthService auth;
  late MockMessagingService messaging;

  Future<void> seedFamily() async {
    await db.collection('families').doc('fam-1').set({
      'name': 'Home Team',
      'members': {
        'alice': {
          'userId': 'alice',
          'displayName': 'Alice',
          'email': 'alice@example.com',
          'role': 'parent',
        },
        'bob': {
          'userId': 'bob',
          'displayName': 'Bob',
          'email': 'bob@example.com',
          'role': 'parent',
        },
      },
    });
    await db
        .collection('users')
        .doc('bob')
        .collection('devices')
        .doc('dev-bob-ok')
        .set({'fcmToken': 'tok-bob-ok', 'platform': 'android'});
    await db
        .collection('users')
        .doc('bob')
        .collection('devices')
        .doc('dev-bob-stale')
        .set({'fcmToken': 'tok-bob-stale', 'platform': 'android'});
    await db
        .collection('users')
        .doc('alice')
        .collection('devices')
        .doc('dev-alice-1')
        .set({'fcmToken': 'tok-alice-1', 'platform': 'android'});
  }

  setUp(() async {
    db = MockFirestoreDatabase();
    auth = MockAuthService();
    messaging = MockMessagingService();
    await seedFamily();
  });

  group('handleRequestPartnerHelp & PartnerHelpService.requestHelp', () {
    test('rejects non-POST with 405 and missing auth with 401', () async {
      final getRes = _TestHttpResponse();
      await handleRequestPartnerHelp(
        _TestHttpRequest(method: 'GET'),
        getRes,
        db: db,
        auth: auth,
        messaging: messaging,
      );
      expect(getRes.statusCode, equals(405));

      final unauthRes = _TestHttpResponse();
      await handleRequestPartnerHelp(
        _TestHttpRequest(method: 'POST', body: {}),
        unauthRes,
        db: db,
        auth: auth,
        messaging: messaging,
      );
      expect(unauthRes.statusCode, equals(401));
    });

    test(
      'creates pending helpRequest for family task, pushes actionable data-only FCM, prunes stale tokens, and deduplicates retries',
      () async {
        final dinner = TaskInstance(
          id: 'I-dinner',
          scheduleId: 'S-dinner',
          ruleId: 'R-dinner',
          title: 'Prep Dinner',
          description: 'Pasta night',
          isFamily: true,
          assignedUserId: 'alice',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 17, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 19, minute: 0),
        );
        await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc(dinner.id)
            .set(dinner.toFirestore());

        messaging.onSend = (tokens) => const FcmMulticastResult(
              successCount: 1,
              failureCount: 1,
              invalidTokens: ['tok-bob-stale'],
            );

        final service = PartnerHelpService(
          db,
          messaging: messaging,
          idGenerator: () => 'HR-1',
        );
        final res = _TestHttpResponse();
        await handleRequestPartnerHelp(
          _TestHttpRequest(
            headers: {'authorization': 'Bearer alice'},
            body: {
              'familyId': 'fam-1',
              'instanceId': 'I-dinner',
              'scheduleId': 'S-dinner',
              'targetUserId': 'bob',
              'reason': 'running_behind',
              'note': 'Stuck in traffic ~30m',
            },
          ),
          res,
          db: db,
          auth: auth,
          service: service,
          now: fixedNow,
        );

        expect(res.statusCode, equals(200));
        final body = res.jsonBody as Map<String, dynamic>;
        expect(body['success'], isTrue);
        expect(body['pushSentCount'], equals(1));

        // HelpRequest persisted under families/fam-1/helpRequests/HR-1
        final storedSnap = await db
            .collection('families')
            .doc('fam-1')
            .collection('helpRequests')
            .doc('HR-1')
            .get();
        expect(storedSnap.exists, isTrue);
        final stored = PartnerHelpRequest.fromMap(
          storedSnap.data()!,
          idOverride: storedSnap.id,
        );
        expect(stored.status, equals(PartnerHelpStatus.pending));
        expect(stored.requestedByName, equals('Alice'));
        expect(stored.targetUserName, equals('Bob'));
        expect(stored.note, equals('Stuck in traffic ~30m'));

        // FCM payload sent as data-only high priority (androidChannelId == null)
        expect(messaging.sentPushes, hasLength(1));
        final push = messaging.sentPushes.first;
        expect(push.androidChannelId, isNull);
        expect(push.data['type'], equals('partner_help_request'));
        expect(push.data['requestId'], equals('HR-1'));
        expect(push.data['taskTitle'], equals('Prep Dinner'));

        // Dead token was automatically pruned from users/bob/devices
        final staleDoc = db
            .collection('users')
            .doc('bob')
            .collection('devices')
            .doc('dev-bob-stale');
        expect(staleDoc.deleteCalls, equals(1));

        // Retrying the same request returns alreadyPending without another push
        final retryRes = _TestHttpResponse();
        await handleRequestPartnerHelp(
          _TestHttpRequest(
            headers: {'authorization': 'Bearer alice'},
            body: {
              'familyId': 'fam-1',
              'instanceId': 'I-dinner',
              'scheduleId': 'S-dinner',
              'targetUserId': 'bob',
            },
          ),
          retryRes,
          db: db,
          auth: auth,
          service: service,
          now: fixedNow,
        );
        expect(retryRes.statusCode, equals(200));
        expect((retryRes.jsonBody as Map)['alreadyPending'], isTrue);
        expect(messaging.sentPushes, hasLength(1));
      },
    );

    test('rejects non-member caller (403) and self-request (400)', () async {
      final service = PartnerHelpService(db, messaging: messaging);

      final nonMember = await service.requestHelp(
        callerUid: 'charlie',
        familyId: 'fam-1',
        instanceId: 'I-1',
        scheduleId: 'S-1',
        targetUserId: 'bob',
      );
      expect(nonMember.statusCode, equals(403));

      final selfReq = await service.requestHelp(
        callerUid: 'alice',
        familyId: 'fam-1',
        instanceId: 'I-1',
        scheduleId: 'S-1',
        targetUserId: 'alice',
      );
      expect(selfReq.statusCode, equals(400));
    });
  });

  group('handleRespondPartnerHelp & PartnerHelpService.respondHelp', () {
    test(
      'accept on family task atomically reassigns assignedUserId and pushes confirmation to requester',
      () async {
        final dinner = TaskInstance(
          id: 'I-dinner',
          scheduleId: 'S-dinner',
          ruleId: 'R-dinner',
          title: 'Prep Dinner',
          description: '',
          isFamily: true,
          assignedUserId: 'alice',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 17, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 19, minute: 0),
        );
        await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc(dinner.id)
            .set(dinner.toFirestore());

        final service = PartnerHelpService(
          db,
          messaging: messaging,
          idGenerator: () => 'HR-fam',
        );
        await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-dinner',
          scheduleId: 'S-dinner',
          targetUserId: 'bob',
          now: fixedNow,
        );
        messaging.sentPushes.clear();

        // Requester Alice cannot accept her own request (403)
        final forbidden = await service.respondHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          requestId: 'HR-fam',
          action: 'accept',
          now: fixedNow,
        );
        expect(forbidden.statusCode, equals(403));

        // Partner Bob accepts via HTTP handler
        final res = _TestHttpResponse();
        await handleRespondPartnerHelp(
          _TestHttpRequest(
            headers: {'authorization': 'Bearer bob'},
            body: {
              'familyId': 'fam-1',
              'requestId': 'HR-fam',
              'action': 'accept',
            },
          ),
          res,
          db: db,
          auth: auth,
          service: service,
          now: fixedNow.add(const Duration(minutes: 5)),
        );

        expect(res.statusCode, equals(200));
        expect((res.jsonBody as Map)['success'], isTrue);

        // TaskInstance reassigned to bob
        final updatedInstSnap = await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc('I-dinner')
            .get();
        final updatedInst = TaskInstance.fromMap({
          ...updatedInstSnap.data()!,
          'id': updatedInstSnap.id,
        });
        expect(updatedInst.assignedUserId, equals('bob'));
        expect(
          updatedInst.statusReason,
          equals(InstanceStatusReason.partnerHandoff.value),
        );

        // Confirmation push sent to Alice
        expect(messaging.sentPushes, hasLength(1));
        expect(messaging.sentPushes.first.tokens, equals(['tok-alice-1']));
        expect(messaging.sentPushes.first.data['status'], equals('accepted'));

        // Second response returns 409 conflict
        final duplicate = await service.respondHelp(
          callerUid: 'bob',
          familyId: 'fam-1',
          requestId: 'HR-fam',
          action: 'decline',
        );
        expect(duplicate.statusCode, equals(409));
      },
    );

    test(
      'accept on personal task promotes one-off family task + instance for partner and skips requester personal instance',
      () async {
        final personal = TaskInstance(
          id: 'I-pers-1',
          scheduleId: 'S-pers-1',
          ruleId: 'R-pers-1',
          title: 'Pick up Dry Cleaning',
          description: 'Before 6 PM',
          isFamily: false,
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 16, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 18, minute: 0),
        );
        await db
            .collection('users')
            .doc('alice')
            .collection('instances')
            .doc(personal.id)
            .set(personal.toFirestore());

        final service = PartnerHelpService(
          db,
          messaging: messaging,
          idGenerator: () => 'HR-p1',
        );
        final reqRes = await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-pers-1',
          scheduleId: 'S-pers-1',
          targetUserId: 'bob',
          estimatedDurationMinutes: 30,
          now: fixedNow,
        );
        expect(reqRes.statusCode, equals(200));
        expect(reqRes.request!.isFamilyTask, isFalse);

        final acceptRes = await service.respondHelp(
          callerUid: 'bob',
          familyId: 'fam-1',
          requestId: 'HR-p1',
          action: 'accept',
          now: fixedNow.add(const Duration(minutes: 2)),
        );
        expect(acceptRes.statusCode, equals(200));
        expect(acceptRes.request!.handoffInstanceId, equals('I-handoff-HR-p1'));

        // One-off family schedule & instance created for Bob
        final handoffSchedSnap = await db
            .collection('families')
            .doc('fam-1')
            .collection('tasks')
            .doc('S-handoff-HR-p1')
            .get();
        expect(handoffSchedSnap.exists, isTrue);
        expect(handoffSchedSnap.data()!['assignedUserId'], equals('bob'));
        expect(handoffSchedSnap.data()!['isFamily'], isTrue);

        final handoffInstSnap = await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc('I-handoff-HR-p1')
            .get();
        expect(handoffInstSnap.exists, isTrue);
        expect(handoffInstSnap.data()!['assignedUserId'], equals('bob'));
        expect(handoffInstSnap.data()!['status'], equals('pending'));

        // Alice's original personal instance marked skipped (partner_handoff)
        final aliceInstSnap = await db
            .collection('users')
            .doc('alice')
            .collection('instances')
            .doc('I-pers-1')
            .get();
        expect(aliceInstSnap.data()!['status'], equals('skipped'));
        expect(
          aliceInstSnap.data()!['statusReason'],
          equals(InstanceStatusReason.partnerHandoff.value),
        );
      },
    );

    test(
        'decline updates status and notifies requester without mutating task; cancel works for requester',
        () async {
      final chore = TaskInstance(
        id: 'I-chore',
        scheduleId: 'S-chore',
        ruleId: 'R-chore',
        title: 'Take Out Trash',
        description: '',
        isFamily: true,
        assignedUserId: 'alice',
        scheduledDate: monday,
        startRelativeTime: const RelativeTime(hour: 18, minute: 0),
        dueRelativeTime: const RelativeTime(hour: 21, minute: 0),
      );
      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc(chore.id)
          .set(chore.toFirestore());

      var nextId = 1;
      final service = PartnerHelpService(
        db,
        messaging: messaging,
        idGenerator: () => 'HR-d${nextId++}',
      );

      await service.requestHelp(
        callerUid: 'alice',
        familyId: 'fam-1',
        instanceId: 'I-chore',
        scheduleId: 'S-chore',
        targetUserId: 'bob',
        now: fixedNow,
      );
      messaging.sentPushes.clear();

      final declineRes = await service.respondHelp(
        callerUid: 'bob',
        familyId: 'fam-1',
        requestId: 'HR-d1',
        action: 'decline',
        now: fixedNow.add(const Duration(minutes: 3)),
      );
      expect(declineRes.statusCode, equals(200));
      expect(declineRes.request!.status, equals(PartnerHelpStatus.declined));
      expect(messaging.sentPushes, hasLength(1));
      expect(messaging.sentPushes.first.data['status'], equals('declined'));

      // Task remains assigned to alice
      final unchanged = await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-chore')
          .get();
      expect(unchanged.data()!['assignedUserId'], equals('alice'));

      // Create second request and cancel as requester Alice
      await service.requestHelp(
        callerUid: 'alice',
        familyId: 'fam-1',
        instanceId: 'I-chore',
        scheduleId: 'S-chore',
        targetUserId: 'bob',
        now: fixedNow,
      );
      final cancelRes = await service.respondHelp(
        callerUid: 'alice',
        familyId: 'fam-1',
        requestId: 'HR-d2',
        action: 'cancel',
        now: fixedNow,
      );
      expect(cancelRes.statusCode, equals(200));
      expect(cancelRes.request!.status, equals(PartnerHelpStatus.cancelled));
    });

    test(
      'B3/M2/M3: ignores spoofed client title/date, rejects invalid ownership/mode/bounds, clears planned slots on accept, and sets APNs category',
      () async {
        // Add third member charlie to fam-1
        await db.collection('families').doc('fam-1').set({
          'name': 'Eastwood',
          'members': {
            'alice': {'displayName': 'Alice', 'role': 'parent'},
            'bob': {'displayName': 'Bob', 'role': 'parent'},
            'charlie': {'displayName': 'Charlie', 'role': 'non-parent'},
          },
        });

        final dinner = TaskInstance(
          id: 'I-plan',
          scheduleId: 'S-plan',
          ruleId: 'R-plan',
          title: 'Real Heavy Chore',
          description: 'Authoritative description',
          isFamily: true,
          assignedUserId: 'alice',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 16, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 19, minute: 0),
          plannedStartMinute: 16 * 60 + 30,
          plannedEndMinute: 17 * 60 + 30,
        );
        await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc(dinner.id)
            .set(dinner.toFirestore());

        final indiv = TaskInstance(
          id: 'I-indiv',
          scheduleId: 'S-indiv',
          ruleId: 'R-indiv',
          title: 'Brush Teeth',
          description: '',
          isFamily: true,
          familyCompletionMode: FamilyCompletionMode.individual,
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 8, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 10, minute: 0),
        );
        await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc(indiv.id)
            .set(indiv.toFirestore());

        final service = PartnerHelpService(
          db,
          messaging: messaging,
          idGenerator: () => 'HR-sec',
        );

        // Individual completion mode rejected (400)
        final indivRes = await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-indiv',
          scheduleId: 'S-indiv',
          targetUserId: 'bob',
          now: fixedNow,
        );
        expect(indivRes.statusCode, equals(400));

        // Third-party member (charlie) cannot hijack alice's assigned task (403)
        final hijackRes = await service.requestHelp(
          callerUid: 'charlie',
          familyId: 'fam-1',
          instanceId: 'I-plan',
          scheduleId: 'S-plan',
          targetUserId: 'bob',
          now: fixedNow,
        );
        expect(hijackRes.statusCode, equals(403));

        // Overlong note rejected (400)
        final longNoteRes = await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-plan',
          scheduleId: 'S-plan',
          targetUserId: 'bob',
          note: 'x' * 301,
          now: fixedNow,
        );
        expect(longNoteRes.statusCode, equals(400));

        // Non-positive estimatedDurationMinutes rejected (400)
        final badDurRes = await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-plan',
          scheduleId: 'S-plan',
          targetUserId: 'bob',
          estimatedDurationMinutes: 0,
          now: fixedNow,
        );
        expect(badDurRes.statusCode, equals(400));

        // Valid request ignores spoofed client title/description/date
        final reqRes = await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-plan',
          scheduleId: 'S-plan',
          targetUserId: 'bob',
          taskTitle: 'Spoofed Tiny Task',
          taskDescription: 'Spoofed desc',
          scheduledDate: monday.addDays(5),
          estimatedDurationMinutes: 60,
          now: fixedNow,
        );
        expect(reqRes.statusCode, equals(200));
        expect(reqRes.request!.taskTitle, equals('Real Heavy Chore'));
        expect(reqRes.request!.taskDescription,
            equals('Authoritative description'));
        expect(reqRes.request!.scheduledDate, equals(monday));
        expect(messaging.sentPushes, hasLength(1));
        expect(
          messaging.sentPushes.first.apnsCategory,
          equals(PartnerHelpService.partnerHelpCategoryId),
        );

        // Competing request to another partner (charlie) while pending with bob -> 409
        final competing = await service.requestHelp(
          callerUid: 'alice',
          familyId: 'fam-1',
          instanceId: 'I-plan',
          scheduleId: 'S-plan',
          targetUserId: 'charlie',
          now: fixedNow,
        );
        expect(competing.statusCode, equals(409));

        // Concurrent double-accept race: exactly one succeeds (200) and one conflicts (409)
        final results = await Future.wait([
          service.respondHelp(
            callerUid: 'bob',
            familyId: 'fam-1',
            requestId: 'HR-sec',
            action: 'accept',
            now: fixedNow,
          ),
          service.respondHelp(
            callerUid: 'bob',
            familyId: 'fam-1',
            requestId: 'HR-sec',
            action: 'accept',
            now: fixedNow,
          ),
        ]);
        final codes = results.map((r) => r.statusCode).toList()..sort();
        expect(codes, equals([200, 409]));

        // Planned start/end cleared on reassigned family instance
        final updatedSnap = await db
            .collection('families')
            .doc('fam-1')
            .collection('instances')
            .doc('I-plan')
            .get();
        final updatedInst = TaskInstance.fromMap({
          ...updatedSnap.data()!,
          'id': updatedSnap.id,
        });
        expect(updatedInst.assignedUserId, equals('bob'));
        expect(updatedInst.plannedStartMinute, isNull);
        expect(updatedInst.plannedEndMinute, isNull);
      },
    );
  });
}
