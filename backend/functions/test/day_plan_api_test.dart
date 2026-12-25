import 'package:core/core.dart';
import 'package:functions/src/handlers/day_plan_api.dart';
import 'package:functions/src/interop/firebase_functions.dart';
import 'package:functions/src/services/day_plan_api_service.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

TaskSchedule _makeSchedule({
  required String id,
  required String title,
  required Duration duration,
  bool isFamily = false,
  TaskPriority priority = TaskPriority.medium,
  OverbookPolicy overbookPolicy = OverbookPolicy.punt,
  FamilyCompletionMode familyCompletionMode = FamilyCompletionMode.anyone,
}) {
  return TaskSchedule(
    id: id,
    title: title,
    description: '',
    priority: priority,
    estimatedDuration: duration,
    isFamily: isFamily,
    familyCompletionMode: familyCompletionMode,
    overbookPolicy: overbookPolicy,
    schedules: [
      OneOffSchedule(
        id: 'R-$id',
        date: const CivilDay(year: 2026, month: 12, day: 28),
        startRelativeTime: const RelativeTime(dayOffset: 0, hour: 8, minute: 0),
        dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 21, minute: 0),
      ),
    ],
  );
}

TaskInstance _makeInstance({
  required String id,
  required String scheduleId,
  required String title,
  CivilDay scheduledDate = const CivilDay(year: 2026, month: 12, day: 28),
  bool isFamily = false,
  String? assignedUserId,
  TaskPriority priority = TaskPriority.medium,
  TaskStatus status = TaskStatus.pending,
  FamilyCompletionMode familyCompletionMode = FamilyCompletionMode.anyone,
  List<String> completedByUserIds = const [],
}) {
  return TaskInstance(
    id: id,
    scheduleId: scheduleId,
    ruleId: 'R-$scheduleId',
    title: title,
    description: '',
    scheduledDate: scheduledDate,
    startRelativeTime: const RelativeTime(dayOffset: 0, hour: 8, minute: 0),
    dueRelativeTime: const RelativeTime(dayOffset: 0, hour: 21, minute: 0),
    isFamily: isFamily,
    assignedUserId: assignedUserId,
    priority: priority,
    status: status,
    familyCompletionMode: familyCompletionMode,
    completedByUserIds: completedByUserIds,
  );
}

UserSettings _standardSettings() {
  return UserSettings(
    hoursAvailable: 8.0,
    planningBufferRatio: 0.0,
    timeBlocks: const [
      DailyTimeBlock(
        id: 'sleep',
        label: 'Sleep',
        category: TimeBlockCategory.sleep,
        protection: TimeBlockProtection.hard,
        startMinute: 22 * 60,
        endMinute: 7 * 60,
      ),
      DailyTimeBlock(
        id: 'work',
        label: 'Work',
        category: TimeBlockCategory.work,
        protection: TimeBlockProtection.hard,
        startMinute: 9 * 60,
        endMinute: 17 * 60,
      ),
      DailyTimeBlock(
        id: 'fun',
        label: 'Fun & Recharge',
        category: TimeBlockCategory.fun,
        protection: TimeBlockProtection.soft,
        startMinute: 20 * 60,
        endMinute: 22 * 60,
      ),
    ],
  );
}

Future<void> _seedUserAndFamily(MockFirestoreDatabase db) async {
  await db.collection('users').doc('user-alice').set({
    'familyId': 'fam-1',
    'timeZoneOffsetMinutes': 0,
  });
  await db.collection('users').doc('user-bob').set({
    'familyId': 'fam-1',
    'timeZoneOffsetMinutes': 0,
  });
  await db
      .collection('users')
      .doc('user-alice')
      .collection('settings')
      .doc('agile')
      .set(_standardSettings().toJson());

  await db.collection('families').doc('fam-1').set({
    'name': 'Eastwood Family',
    'members': {
      'user-alice': {'displayName': 'Alice', 'role': 'parent'},
      'user-bob': {'displayName': 'Bob', 'role': 'parent'},
    },
  });
}

void main() {
  group('DayPlanApiService & HTTP handlers', () {
    late MockFirestoreDatabase db;
    late MockAuthService auth;
    late DayPlanApiService service;

    // Monday 2026-12-28 10:00 UTC (inside Work 09:00-17:00)
    final fixedNow = DateTime.utc(2026, 12, 28, 10, 0);

    setUp(() async {
      db = MockFirestoreDatabase();
      auth = MockAuthService();
      service = DayPlanApiService(db);
      await _seedUserAndFamily(db);
    });

    test('GET /dayPlan validates HTTP method, Bearer auth, and date param',
        () async {
      final resBadMethod = TestHttpResponse();
      await handleGetDayPlan(
        TestHttpRequest(method: 'DELETE'),
        resBadMethod,
        db: db,
        auth: auth,
      );
      expect(resBadMethod.statusCode, 405);

      final resUnauth = TestHttpResponse();
      await handleGetDayPlan(
        TestHttpRequest(method: 'GET'),
        resUnauth,
        db: db,
        auth: auth,
      );
      expect(resUnauth.statusCode, 401);

      final resBadDate = TestHttpResponse();
      await handleGetDayPlan(
        TestHttpRequest(
          method: 'GET',
          headers: {'authorization': 'Bearer user-alice'},
          query: {'date': 'not-a-date'},
        ),
        resBadDate,
        db: db,
        auth: auth,
      );
      expect(resBadDate.statusCode, 400);
    });

    test(
        'GET /dayPlan computes snapshot with active block, personal+family tasks, partner help & excludes other member tasks',
        () async {
      final s1 = _makeSchedule(
        id: 'S-1',
        title: 'Water Plants',
        duration: const Duration(minutes: 30),
      );
      final sFam = _makeSchedule(
        id: 'S-fam',
        title: 'Prep Dinner',
        duration: const Duration(minutes: 45),
        isFamily: true,
        priority: TaskPriority.high,
      );
      final sBob = _makeSchedule(
        id: 'S-bob',
        title: 'Mow Lawn',
        duration: const Duration(minutes: 60),
        isFamily: true,
      );

      await db
          .collection('users')
          .doc('user-alice')
          .collection('tasks')
          .doc(s1.id)
          .set(s1.toFirestore());
      await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-1')
          .set(
            _makeInstance(
              id: 'I-1',
              scheduleId: s1.id,
              title: s1.title,
            ).toFirestore(),
          );
      await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-done')
          .set(
            _makeInstance(
              id: 'I-done',
              scheduleId: s1.id,
              title: 'Morning Stretch',
              status: TaskStatus.completed,
            ).toFirestore(),
          );

      await db
          .collection('families')
          .doc('fam-1')
          .collection('tasks')
          .doc(sFam.id)
          .set(sFam.toFirestore());
      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-fam')
          .set(
            _makeInstance(
              id: 'I-fam',
              scheduleId: sFam.id,
              title: sFam.title,
              isFamily: true,
              priority: TaskPriority.high,
            ).toFirestore(),
          );

      await db
          .collection('families')
          .doc('fam-1')
          .collection('tasks')
          .doc(sBob.id)
          .set(sBob.toFirestore());
      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-bob')
          .set(
            _makeInstance(
              id: 'I-bob',
              scheduleId: sBob.id,
              title: sBob.title,
              isFamily: true,
              assignedUserId: 'user-bob',
            ).toFirestore(),
          );

      // Incoming pending help request from Bob to Alice
      final helpReq = PartnerHelpRequest(
        id: 'HR-1',
        familyId: 'fam-1',
        instanceId: 'I-bob',
        scheduleId: sBob.id,
        isFamilyTask: true,
        taskTitle: 'Mow Lawn',
        scheduledDate: const CivilDay(year: 2026, month: 12, day: 28),
        requestedByUserId: 'user-bob',
        requestedByName: 'Bob',
        targetUserId: 'user-alice',
        targetUserName: 'Alice',
        reason: PartnerHelpReason.runningBehind,
        note: 'Stuck in traffic',
        status: PartnerHelpStatus.pending,
        createdAt: fixedNow,
      );
      await db
          .collection('families')
          .doc('fam-1')
          .collection('helpRequests')
          .doc(helpReq.id)
          .set(helpReq.toMap());

      final res = TestHttpResponse();
      await handleGetDayPlan(
        TestHttpRequest(
          method: 'GET',
          headers: {'authorization': 'Bearer user-alice'},
          query: {'tzOffsetMinutes': '0'},
        ),
        res,
        db: db,
        auth: auth,
        now: fixedNow,
      );

      expect(res.statusCode, 200);
      final payload = res.responseData as Map<String, dynamic>;
      expect(payload['success'], isTrue);

      final snapshot = DayPlanTileSnapshot.fromJson(
        Map<String, dynamic>.from(payload['snapshot'] as Map),
      );
      expect(snapshot.day, const CivilDay(year: 2026, month: 12, day: 28));
      expect(snapshot.activeBlockLabel, 'Work');
      expect(snapshot.activeBlockCategory, TimeBlockCategory.work);
      expect(snapshot.nextOpenMinute, 17 * 60);
      expect(snapshot.completedTodayCount, 1);
      expect(snapshot.remainingPendingCount, 2);
      expect(snapshot.upNext.map((t) => t.instanceId),
          containsAll(['I-1', 'I-fam']));
      expect(
          snapshot.upNext.map((t) => t.instanceId), isNot(contains('I-bob')));
      expect(snapshot.incomingHelpRequests, hasLength(1));
      expect(snapshot.incomingHelpRequests.first.requestId, 'HR-1');
      expect(snapshot.familyId, 'fam-1');
      expect(snapshot.defaultPartnerUserId, 'user-bob');
      expect(snapshot.defaultPartnerName, 'Bob');
    });

    test(
        'POST /completeTask completes and uncompletes personal task and returns fresh snapshot',
        () async {
      final s1 = _makeSchedule(
        id: 'S-1',
        title: 'Take Vitamins',
        duration: const Duration(minutes: 15),
      );
      await db
          .collection('users')
          .doc('user-alice')
          .collection('tasks')
          .doc(s1.id)
          .set(s1.toFirestore());
      await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-1')
          .set(
            _makeInstance(
              id: 'I-1',
              scheduleId: s1.id,
              title: s1.title,
            ).toFirestore(),
          );

      final resComplete = TestHttpResponse();
      await handleCompleteTask(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'instanceId': 'I-1', 'tzOffsetMinutes': 0},
        ),
        resComplete,
        db: db,
        auth: auth,
        now: fixedNow,
      );

      expect(resComplete.statusCode, 200);
      final body1 = resComplete.responseData as Map<String, dynamic>;
      expect(body1['success'], isTrue);
      expect(body1['status'], 'completed');
      final snap1 = DayPlanTileSnapshot.fromJson(
        Map<String, dynamic>.from(body1['snapshot'] as Map),
      );
      expect(snap1.completedTodayCount, 1);
      expect(snap1.upNext, isEmpty);

      // Reopen via uncomplete: true
      final resUncomplete = TestHttpResponse();
      await handleCompleteTask(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'instanceId': 'I-1', 'uncomplete': true, 'tzOffsetMinutes': 0},
        ),
        resUncomplete,
        db: db,
        auth: auth,
        now: fixedNow,
      );
      expect(resUncomplete.statusCode, 200);
      final body2 = resUncomplete.responseData as Map<String, dynamic>;
      expect(body2['status'], 'pending');
      final snap2 = DayPlanTileSnapshot.fromJson(
        Map<String, dynamic>.from(body2['snapshot'] as Map),
      );
      expect(snap2.completedTodayCount, 0);
      expect(snap2.upNext, hasLength(1));
    });

    test(
        'POST /completeTask enforces family assignment permissions and individual completion mode',
        () async {
      // Task assigned to Bob -> Alice gets 403
      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-bob-only')
          .set(
            _makeInstance(
              id: 'I-bob-only',
              scheduleId: 'S-bob',
              title: 'Bob Task',
              isFamily: true,
              assignedUserId: 'user-bob',
            ).toFirestore(),
          );

      final forbiddenRes = await service.completeTask(
        callerUid: 'user-alice',
        instanceId: 'I-bob-only',
        now: fixedNow,
      );
      expect(forbiddenRes.success, isFalse);
      expect(forbiddenRes.statusCode, 403);

      // Individual family task: Alice completes -> status still pending until Bob also completes
      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-ind')
          .set(
            _makeInstance(
              id: 'I-ind',
              scheduleId: 'S-ind',
              title: 'Brush Teeth',
              isFamily: true,
              familyCompletionMode: FamilyCompletionMode.individual,
            ).toFirestore(),
          );

      final aliceDone = await service.completeTask(
        callerUid: 'user-alice',
        instanceId: 'I-ind',
        now: fixedNow,
      );
      expect(aliceDone.success, isTrue);
      expect(aliceDone.taskStatus, 'pending');

      final bobDone = await service.completeTask(
        callerUid: 'user-bob',
        instanceId: 'I-ind',
        now: fixedNow,
      );
      expect(bobDone.success, isTrue);
      expect(bobDone.taskStatus, 'completed');
    });

    test(
        'POST /replanDay defaults to confirm-first preview (apply: false) and mutates only when apply: true',
        () async {
      // Open time after 19:00 is only 1 hour (19:00-20:00) before Fun (20:00-22:00).
      // Seed 2 tasks: a 60m high-priority flexible task + a 60m low-priority skippable task.
      final sPunt = _makeSchedule(
        id: 'S-punt',
        title: 'Organize Closet',
        duration: const Duration(minutes: 60),
        priority: TaskPriority.high,
        overbookPolicy: OverbookPolicy.punt,
      );
      final sSkip = _makeSchedule(
        id: 'S-skip',
        title: 'Quick Dusting',
        duration: const Duration(minutes: 60),
        priority: TaskPriority.low,
        overbookPolicy: OverbookPolicy.skip,
      );

      for (final s in [sPunt, sSkip]) {
        await db
            .collection('users')
            .doc('user-alice')
            .collection('tasks')
            .doc(s.id)
            .set(s.toFirestore());
      }
      await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-punt')
          .set(
            _makeInstance(
              id: 'I-punt',
              scheduleId: sPunt.id,
              title: sPunt.title,
              priority: TaskPriority.high,
            ).toFirestore(),
          );
      await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-skip')
          .set(
            _makeInstance(
              id: 'I-skip',
              scheduleId: sSkip.id,
              title: sSkip.title,
              priority: TaskPriority.low,
            ).toFirestore(),
          );

      // 18:30 UTC + 30m behind -> effectiveStart 19:00 (only 60m open before Fun 20:00-22:00).
      // One 60m task fits, the low-priority skippable task should be proposed as skip.
      final lateNow = DateTime.utc(2026, 12, 28, 18, 30);

      // Preview call (omit apply -> defaults to false!)
      final previewRes = TestHttpResponse();
      await handleReplanDay(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'delayMinutes': 30, 'tzOffsetMinutes': 0},
        ),
        previewRes,
        db: db,
        auth: auth,
        now: lateNow,
      );

      expect(previewRes.statusCode, 200);
      final previewJson = previewRes.responseData as Map<String, dynamic>;
      expect(previewJson['success'], isTrue);
      expect(previewJson['applied'], isFalse);
      expect(previewJson['appliedCount'], 0);
      final proposal = previewJson['proposal'] as Map<String, dynamic>;
      expect(proposal['hasMajorChanges'], isTrue);

      // Verify Firestore was NOT mutated during preview!
      final skipBefore = await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-skip')
          .get();
      expect(skipBefore.data()?['status'], 'pending');

      // Now explicitly apply
      final applyRes = TestHttpResponse();
      await handleReplanDay(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'delayMinutes': 30, 'apply': true, 'tzOffsetMinutes': 0},
        ),
        applyRes,
        db: db,
        auth: auth,
        now: lateNow,
      );

      expect(applyRes.statusCode, 200);
      final applyJson = applyRes.responseData as Map<String, dynamic>;
      expect(applyJson['success'], isTrue);
      expect(applyJson['applied'], isTrue);
      expect((applyJson['appliedCount'] as int), greaterThanOrEqualTo(1));
      expect(applyJson['previousSnapshots'], isA<List>());
      expect((applyJson['previousSnapshots'] as List), isNotEmpty);

      // Verify Firestore now reflects the skip
      final skipAfter = await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-skip')
          .get();
      expect(skipAfter.data()?['status'], 'skipped');
    });

    test(
        'POST /replanDay preserves originalScheduledDate on punt and validates bounds',
        () async {
      final s1 = _makeSchedule(
        id: 'S-1',
        title: 'Deep Clean Kitchen',
        duration: const Duration(minutes: 90),
        priority: TaskPriority.medium,
        overbookPolicy: OverbookPolicy.punt,
      );
      await db
          .collection('users')
          .doc('user-alice')
          .collection('tasks')
          .doc(s1.id)
          .set(s1.toFirestore());
      await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-1')
          .set(
            _makeInstance(
              id: 'I-1',
              scheduleId: s1.id,
              title: s1.title,
            ).toFirestore(),
          );

      // Invalid delayMinutes -> 400
      final badDelay = await service.replanDay(
        callerUid: 'user-alice',
        delayMinutes: -10,
      );
      expect(badDelay.statusCode, 400);

      // At 19:30 with 30m open before Fun, a 90m puntable task must punt to next day
      final result = await service.replanDay(
        callerUid: 'user-alice',
        delayMinutes: 0,
        apply: true,
        tzOffsetMinutes: 0,
        now: DateTime.utc(2026, 12, 28, 19, 30),
      );

      expect(result.success, isTrue);
      expect(result.applied, isTrue);
      expect(result.appliedCount, 1);

      final updatedSnap = await db
          .collection('users')
          .doc('user-alice')
          .collection('instances')
          .doc('I-1')
          .get();
      final updatedInst = TaskInstance.fromMap(updatedSnap.data()!, id: 'I-1');
      expect(updatedInst.scheduledDate,
          const CivilDay(year: 2026, month: 12, day: 29));
      expect(updatedInst.originalScheduledDate,
          const CivilDay(year: 2026, month: 12, day: 28));
      expect(updatedInst.statusReason, InstanceStatusReason.userPunted.value);
    });

    test(
        'handlers enforce strict 400 validation on non-list selectedChangeIds, non-string fields, and malformed/out-of-range numbers',
        () async {
      final resBadSelected = TestHttpResponse();
      await handleReplanDay(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'apply': true, 'selectedChangeIds': 'punt:I-1'},
        ),
        resBadSelected,
        db: db,
        auth: auth,
        now: fixedNow,
      );
      expect(resBadSelected.statusCode, 400);

      final resBadInstanceId = TestHttpResponse();
      await handleCompleteTask(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'instanceId': 12345},
        ),
        resBadInstanceId,
        db: db,
        auth: auth,
        now: fixedNow,
      );
      expect(resBadInstanceId.statusCode, 400);

      final resBadDelay = TestHttpResponse();
      await handleReplanDay(
        TestHttpRequest(
          method: 'POST',
          headers: {'authorization': 'Bearer user-alice'},
          body: {'delayMinutes': 'not-a-number'},
        ),
        resBadDelay,
        db: db,
        auth: auth,
        now: fixedNow,
      );
      expect(resBadDelay.statusCode, 400);

      final resBadTz = TestHttpResponse();
      await handleGetDayPlan(
        TestHttpRequest(
          method: 'GET',
          headers: {'authorization': 'Bearer user-alice'},
          query: {'tzOffsetMinutes': '9999'},
        ),
        resBadTz,
        db: db,
        auth: auth,
        now: fixedNow,
      );
      expect(resBadTz.statusCode, 400);
    });

    test(
        'completeTask is idempotent on retry, preserves legacy isFamily, and marks assigned individual task complete',
        () async {
      final legacyMap = _makeInstance(
        id: 'I-legacy-fam',
        scheduleId: 'S-fam',
        title: 'Take Meds',
        isFamily: true,
        assignedUserId: 'user-alice',
        familyCompletionMode: FamilyCompletionMode.individual,
      ).toFirestore()
        ..remove('isFamily');

      await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-legacy-fam')
          .set(legacyMap);

      final firstComplete = await service.completeTask(
        callerUid: 'user-alice',
        instanceId: 'I-legacy-fam',
        now: fixedNow,
      );
      expect(firstComplete.success, isTrue);
      expect(firstComplete.taskStatus, 'completed');

      final stored1 = await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-legacy-fam')
          .get();
      expect(stored1.data()?['isFamily'], isTrue);
      expect(stored1.data()?['statusReason'],
          InstanceStatusReason.userCompleted.value);
      final originalCompletedAt = stored1.data()?['completedAt'];

      // Retry 5 minutes later -> idempotent, must NOT overwrite completedAt
      final retryComplete = await service.completeTask(
        callerUid: 'user-alice',
        instanceId: 'I-legacy-fam',
        now: fixedNow.add(const Duration(minutes: 5)),
      );
      expect(retryComplete.success, isTrue);
      final stored2 = await db
          .collection('families')
          .doc('fam-1')
          .collection('instances')
          .doc('I-legacy-fam')
          .get();
      expect(stored2.data()?['completedAt'], equals(originalCompletedAt));
    });
  });
}
