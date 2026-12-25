import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:nothing_ever_happens/logic/app_clock.dart';
import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/civil_day.dart';
import 'package:nothing_ever_happens/logic/family.dart';
import 'package:nothing_ever_happens/logic/family_repository.dart';
import 'package:nothing_ever_happens/logic/partner_help_client.dart';
import 'package:nothing_ever_happens/logic/partner_help_repository.dart';
import 'package:nothing_ever_happens/logic/relative_time.dart';
import 'package:nothing_ever_happens/logic/task_instance.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/logic/task_schedule.dart';
import 'package:nothing_ever_happens/logic/user_settings.dart';
import 'package:nothing_ever_happens/logic/user_settings_repository.dart';
import 'package:nothing_ever_happens/widgets/ask_partner_help_sheet.dart';
import 'package:nothing_ever_happens/widgets/incoming_help_requests_banner.dart';
import 'package:nothing_ever_happens/widgets/running_behind_sheet.dart';

import '../screens/home_screen_test.mocks.dart';
import '../test_helper.dart';

class _FakeAuthUser extends Fake implements User {
  final String _uid;
  _FakeAuthUser(this._uid);

  @override
  String get uid => _uid;
}

class _RecordingPartnerHelpClient extends Fake implements PartnerHelpClient {
  final List<Map<String, dynamic>> sentRequests = [];
  final List<Map<String, dynamic>> sentResponses = [];
  PartnerHelpClientResponse nextRequestResponse =
      const PartnerHelpClientResponse(success: true, statusCode: 201);
  PartnerHelpClientResponse nextRespondResponse =
      const PartnerHelpClientResponse(success: true, statusCode: 200);

  @override
  Future<PartnerHelpClientResponse> requestPartnerHelp({
    required String familyId,
    required String instanceId,
    required String scheduleId,
    required String targetUserId,
    required String taskTitle,
    String? taskDescription,
    required CivilDay scheduledDate,
    int? estimatedDurationMinutes,
    bool isFamilyTask = true,
    PartnerHelpReason reason = PartnerHelpReason.runningBehind,
    String? note,
  }) async {
    sentRequests.add({
      'familyId': familyId,
      'instanceId': instanceId,
      'scheduleId': scheduleId,
      'targetUserId': targetUserId,
      'taskTitle': taskTitle,
      'scheduledDate': scheduledDate,
      'estimatedDurationMinutes': estimatedDurationMinutes,
      'isFamilyTask': isFamilyTask,
      'reason': reason,
      'note': note,
    });
    return nextRequestResponse;
  }

  @override
  Future<PartnerHelpClientResponse> respondPartnerHelp({
    required String familyId,
    required String requestId,
    required String action,
  }) async {
    sentResponses.add({
      'familyId': familyId,
      'requestId': requestId,
      'action': action,
    });
    return nextRespondResponse;
  }

  @override
  void dispose() {}
}

void main() {
  const monday = CivilDay(year: 2026, month: 12, day: 28);

  setUp(() {
    AppClock.setMockTime(DateTime(2026, 12, 28, 10, 0));
  });

  tearDown(AppClock.reset);

  group('IncomingHelpRequestsBanner', () {
    testWidgets('renders SizedBox.shrink when there are no pending requests', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            incomingHelpRequestsProvider.overrideWith(
              (ref) => Stream.value(const []),
            ),
          ],
          child: buildTestableWidget(
            child: const Scaffold(body: IncomingHelpRequestsBanner()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('incoming_help_requests_banner')),
        findsNothing,
      );
    });

    testWidgets(
      'displays pending request card and sends accept / decline responses',
      (tester) async {
        final fakeClient = _RecordingPartnerHelpClient();
        final req = PartnerHelpRequest(
          id: 'H-1',
          familyId: 'fam-1',
          instanceId: 'I-1',
          scheduleId: 'S-1',
          taskTitle: 'Pick up kids',
          scheduledDate: monday,
          isFamilyTask: true,
          requestedByUserId: 'user-a',
          requestedByName: 'Alex',
          targetUserId: 'user-b',
          targetUserName: 'Sarah',
          reason: PartnerHelpReason.runningBehind,
          note: 'Meeting ran late',
          status: PartnerHelpStatus.pending,
          createdAt: DateTime.utc(2026, 12, 28, 15, 0),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              incomingHelpRequestsProvider.overrideWith(
                (ref) => Stream.value([req]),
              ),
              partnerHelpClientProvider.overrideWithValue(fakeClient),
            ],
            child: buildTestableWidget(
              child: const Scaffold(body: IncomingHelpRequestsBanner()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('incoming_help_card_H-1')), findsOneWidget);
        expect(find.text('Alex asked for help'), findsOneWidget);
        expect(find.text('Pick up kids'), findsOneWidget);
        expect(find.text('Meeting ran late'), findsOneWidget);

        await tester.tap(find.byKey(const Key('incoming_help_accept_H-1')));
        await tester.pumpAndSettle();

        expect(fakeClient.sentResponses, hasLength(1));
        expect(fakeClient.sentResponses.first['action'], equals('accept'));
        expect(fakeClient.sentResponses.first['requestId'], equals('H-1'));
        expect(find.text('Accepted "Pick up kids"'), findsOneWidget);

        await tester.tap(find.byKey(const Key('incoming_help_decline_H-1')));
        await tester.pumpAndSettle();

        expect(fakeClient.sentResponses, hasLength(2));
        expect(fakeClient.sentResponses[1]['action'], equals('decline'));
      },
    );
  });

  group('AskPartnerHelpSheet', () {
    testWidgets(
      'shows partner availability hints, reason chips, note input, and sends help request',
      (tester) async {
        final fakeClient = _RecordingPartnerHelpClient();
        final members = [
          const FamilyMember(
            userId: 'user-a',
            displayName: 'Alex',
            email: 'alex@example.com',
            role: FamilyRole.parent,
          ),
          const FamilyMember(
            userId: 'user-b',
            displayName: 'Sarah',
            email: 'sarah@example.com',
            role: FamilyRole.parent,
          ),
        ];
        final instance = TaskInstance(
          id: 'I-10',
          scheduleId: 'S-10',
          ruleId: 'R-10',
          title: 'Cook Dinner',
          description: 'Pasta night',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 17, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 19, minute: 0),
          isFamily: true,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              partnerHelpClientProvider.overrideWithValue(fakeClient),
              partnerAvailabilityProvider((
                partnerUserId: 'user-b',
                day: monday,
              )).overrideWith(
                (ref) async => const PartnerAvailabilitySummary(
                  day: monday,
                  hasTimeBlocks: true,
                  remainingOpenMinutes: 120,
                  nextFreeStartMinute: 17 * 60 + 30,
                  isCurrentlyBusy: true,
                  currentBlockLabel: 'Work',
                ),
              ),
            ],
            child: buildTestableWidget(
              child: Scaffold(
                body: Builder(
                  builder: (context) => ElevatedButton(
                    onPressed: () => AskPartnerHelpSheet.show(
                      context,
                      familyId: 'fam-1',
                      familyMembers: members,
                      currentUserId: 'user-a',
                      instance: instance,
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.text('Ask Partner for Help'), findsOneWidget);
        expect(find.text('Sarah'), findsOneWidget);
        expect(find.text('Alex'), findsNothing);
        expect(find.textContaining('In Work'), findsOneWidget);

        await tester.tap(
          find.byKey(const Key('ask_partner_reason_overbooked')),
        );
        await tester.enterText(
          find.byKey(const Key('ask_partner_note_field')),
          'Traffic jam on I-5',
        );
        await tester.tap(find.byKey(const Key('ask_partner_send_button')));
        await tester.pumpAndSettle();

        expect(fakeClient.sentRequests, hasLength(1));
        expect(fakeClient.sentRequests.first['targetUserId'], equals('user-b'));
        expect(
          fakeClient.sentRequests.first['reason'],
          equals(PartnerHelpReason.overbooked),
        );
        expect(
          fakeClient.sentRequests.first['note'],
          equals('Traffic jam on I-5'),
        );
        expect(find.text('Help request sent to Sarah'), findsOneWidget);
      },
    );

    testWidgets(
      'M1 & L2: renders day-neutral availability hint on future dates and shows inline error banner on failure',
      (tester) async {
        final fakeClient = _RecordingPartnerHelpClient()
          ..nextRequestResponse = const PartnerHelpClientResponse(
            success: false,
            statusCode: 409,
            error: 'Already pending with another member',
          );
        final members = [
          const FamilyMember(
            userId: 'user-a',
            displayName: 'Alex',
            email: 'alex@example.com',
            role: FamilyRole.parent,
          ),
          const FamilyMember(
            userId: 'user-b',
            displayName: 'Sarah',
            email: 'sarah@example.com',
            role: FamilyRole.parent,
          ),
        ];
        final tomorrow = monday.addDays(1);
        final futureInstance = TaskInstance(
          id: 'I-future',
          scheduleId: 'S-future',
          ruleId: 'R-future',
          title: 'Grocery Run',
          description: '',
          scheduledDate: tomorrow,
          startRelativeTime: const RelativeTime(hour: 10, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 12, minute: 0),
          isFamily: true,
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              partnerHelpClientProvider.overrideWithValue(fakeClient),
              partnerAvailabilityProvider((
                partnerUserId: 'user-b',
                day: tomorrow,
              )).overrideWith(
                (ref) async => PartnerAvailabilitySummary(
                  day: tomorrow,
                  hasTimeBlocks: true,
                  remainingOpenMinutes: 180,
                  nextFreeStartMinute: 7 * 60,
                  isCurrentlyBusy: false,
                ),
              ),
            ],
            child: buildTestableWidget(
              child: Scaffold(
                body: Builder(
                  builder: (context) => ElevatedButton(
                    onPressed: () => AskPartnerHelpSheet.show(
                      context,
                      familyId: 'fam-1',
                      familyMembers: members,
                      currentUserId: 'user-a',
                      instance: futureInstance,
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.text('~3h open'), findsOneWidget);
        expect(find.textContaining('today'), findsNothing);

        await tester.tap(find.byKey(const Key('ask_partner_send_button')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('ask_partner_error_banner')),
          findsOneWidget,
        );
        expect(
          find.textContaining('Already pending with another member'),
          findsOneWidget,
        );
      },
    );
  });

  group('RunningBehindSheet Ask Partner conflict entry point', () {
    testWidgets(
      'shows Ask Partner button on overbooked conflict cards when user has a family partner',
      (tester) async {
        final mockRepo = MockTaskRepository();
        final fakeUser = _FakeAuthUser('user-a');

        const tightSettings = UserSettings(
          hoursAvailable: 1.0,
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
              startMinute: 10 * 60 + 30,
              endMinute: 22 * 60,
            ),
          ],
        );

        final mustDoSchedule = TaskSchedule(
          id: 'S-must',
          title: 'School Pickup',
          description: '',
          estimatedDuration: const Duration(minutes: 60),
          overbookPolicy: OverbookPolicy.mustDo,
          schedules: [
            OneOffSchedule(
              id: 'R-must',
              date: monday,
              startRelativeTime: const RelativeTime(hour: 10, minute: 0),
              dueRelativeTime: const RelativeTime(hour: 12, minute: 0),
            ),
          ],
        );
        final mustDoInstance = TaskInstance(
          id: 'I-must',
          scheduleId: 'S-must',
          ruleId: 'R-must',
          title: 'School Pickup',
          description: '',
          scheduledDate: monday,
          startRelativeTime: const RelativeTime(hour: 10, minute: 0),
          dueRelativeTime: const RelativeTime(hour: 12, minute: 0),
        );

        final family = Family(
          id: 'fam-1',
          name: 'Eastwood Family',
          members: {
            'user-a': const FamilyMember(
              userId: 'user-a',
              displayName: 'Alex',
              email: 'alex@example.com',
              role: FamilyRole.parent,
            ),
            'user-b': const FamilyMember(
              userId: 'user-b',
              displayName: 'Sarah',
              email: 'sarah@example.com',
              role: FamilyRole.parent,
            ),
          },
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authStateProvider.overrideWith((ref) => Stream.value(fakeUser)),
              taskRepositoryProvider.overrideWithValue(mockRepo),
              userSettingsProvider.overrideWith(
                (ref) => Stream.value(tightSettings),
              ),
              taskSchedulesProvider.overrideWith(
                (ref) => Stream.value([mustDoSchedule]),
              ),
              taskInstancesProvider.overrideWith(
                (ref) => Stream.value([mustDoInstance]),
              ),
              familyProfileStreamProvider.overrideWith(
                (ref) => Stream.value(
                  const FamilyProfile(familyId: 'fam-1', familyRole: 'parent'),
                ),
              ),
              familyStreamProvider(
                'fam-1',
              ).overrideWith((ref) => Stream.value(family)),
              partnerAvailabilityProvider((
                partnerUserId: 'user-b',
                day: monday,
              )).overrideWith((ref) async => null),
            ],
            child: buildTestableWidget(
              child: const Scaffold(
                body: RunningBehindSheet(initialDelayMinutes: 30),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final askPartnerBtn = find.byKey(
          const Key('running_behind_ask_partner_I-must'),
        );
        expect(askPartnerBtn, findsOneWidget);

        await tester.tap(askPartnerBtn);
        await tester.pumpAndSettle();

        expect(find.text('Ask Partner for Help'), findsOneWidget);
        expect(find.text('Sarah'), findsOneWidget);
      },
    );
  });
}
