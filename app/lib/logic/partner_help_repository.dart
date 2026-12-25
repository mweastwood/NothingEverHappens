import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_clock.dart';
import 'auth_repository.dart';
import 'civil_day.dart';
import 'family_repository.dart';
import 'firestore_paths.dart';
import 'partner_help_client.dart';
import 'task_repository.dart';
import 'user_settings.dart';

/// Repository streaming live family partner help requests and reading
/// family-readable partner [UserSettings] (`users/{partnerUid}/settings/agile`)
/// to compute availability hints.
class PartnerHelpRepository {
  final FirebaseFirestore _firestore;

  PartnerHelpRepository({FirebaseFirestore? firestore})
    : _firestore = firestore ?? FirebaseFirestore.instance;

  /// Streams all help requests for [familyId], sorted newest first.
  Stream<List<PartnerHelpRequest>> watchFamilyHelpRequests(String familyId) {
    if (familyId.isEmpty) return Stream.value(const []);
    return _firestore
        .collection(FirestorePaths.families)
        .doc(familyId)
        .collection(FirestorePaths.helpRequests)
        .snapshots()
        .map((snapshot) {
          final list = snapshot.docs
              .map(
                (doc) =>
                    PartnerHelpRequest.fromMap(doc.data(), idOverride: doc.id),
              )
              .toList();
          list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
          return list;
        });
  }

  /// Reads a family member's [UserSettings] document (`users/{partnerUserId}/settings/agile`),
  /// which is family-readable under `firestore.rules`.
  Future<UserSettings?> fetchPartnerSettings(String partnerUserId) async {
    if (partnerUserId.isEmpty) return null;
    try {
      final snap = await _firestore
          .collection(FirestorePaths.users)
          .doc(partnerUserId)
          .collection(FirestorePaths.settings)
          .doc('agile')
          .get();
      if (!snap.exists || snap.data() == null) return null;
      return UserSettings.fromJson(Map<String, dynamic>.from(snap.data()!));
    } catch (_) {
      return null;
    }
  }

  /// Computes a [PartnerAvailabilitySummary] for [partnerUserId] on [day].
  /// Pass [nowMinuteOfDay] for today, or `null` for future days.
  Future<PartnerAvailabilitySummary?> getPartnerAvailability({
    required String partnerUserId,
    required CivilDay day,
    int? nowMinuteOfDay,
  }) async {
    final settings = await fetchPartnerSettings(partnerUserId);
    if (settings == null) return null;
    return PartnerAvailabilityCalculator.compute(
      partnerSettings: settings,
      day: day,
      nowMinuteOfDay: nowMinuteOfDay,
    );
  }
}

final Provider<PartnerHelpRepository?> partnerHelpRepositoryProvider =
    Provider<PartnerHelpRepository?>((ref) {
      final firestore = ref.watch(firestoreProvider);
      if (firestore == null) return null;
      return PartnerHelpRepository(firestore: firestore);
    });

/// Streams live pending help requests addressed to the currently signed-in user.
final StreamProvider<List<PartnerHelpRequest>> incomingHelpRequestsProvider =
    StreamProvider<List<PartnerHelpRequest>>((ref) {
      final currentUserId = ref.watch(authStateProvider).value?.uid;
      if (currentUserId == null || currentUserId.isEmpty) {
        return Stream.value(const []);
      }
      final familyId = ref.watch(familyProfileStreamProvider).value?.familyId;
      if (familyId == null || familyId.isEmpty) {
        return Stream.value(const []);
      }
      final repo = ref.watch(partnerHelpRepositoryProvider);
      if (repo == null) return Stream.value(const []);

      return repo.watchFamilyHelpRequests(familyId).map((requests) {
        return requests
            .where((r) => r.isPending && r.targetUserId == currentUserId)
            .toList(growable: false);
      });
    });

/// Streams live pending help requests created by the currently signed-in user.
final StreamProvider<List<PartnerHelpRequest>> outgoingHelpRequestsProvider =
    StreamProvider<List<PartnerHelpRequest>>((ref) {
      final currentUserId = ref.watch(authStateProvider).value?.uid;
      if (currentUserId == null || currentUserId.isEmpty) {
        return Stream.value(const []);
      }
      final familyId = ref.watch(familyProfileStreamProvider).value?.familyId;
      if (familyId == null || familyId.isEmpty) {
        return Stream.value(const []);
      }
      final repo = ref.watch(partnerHelpRepositoryProvider);
      if (repo == null) return Stream.value(const []);

      return repo.watchFamilyHelpRequests(familyId).map((requests) {
        return requests
            .where((r) => r.isPending && r.requestedByUserId == currentUserId)
            .toList(growable: false);
      });
    });

/// Computes a live availability hint for a specific family partner on [day].
final partnerAvailabilityProvider = FutureProvider.autoDispose
    .family<
      PartnerAvailabilitySummary?,
      ({String partnerUserId, CivilDay day})
    >((ref, args) async {
      final repo = ref.watch(partnerHelpRepositoryProvider);
      if (repo == null) return null;
      final now = AppClock.now;
      final isToday = args.day == CivilDay.fromDateTime(now);
      return repo.getPartnerAvailability(
        partnerUserId: args.partnerUserId,
        day: args.day,
        nowMinuteOfDay: isToday ? (now.hour * 60 + now.minute) : null,
      );
    });
