import 'dart:io';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nothing_ever_happens/logic/app_logger.dart';
import 'package:nothing_ever_happens/logic/auth_repository.dart';
import 'package:nothing_ever_happens/logic/error_handler.dart';
import 'package:nothing_ever_happens/logic/hive_local_data_source.dart';
import 'package:nothing_ever_happens/logic/subscription_service.dart';
import 'package:nothing_ever_happens/logic/task_repository.dart';
import 'package:nothing_ever_happens/logic/task_sync_service.dart';

class _SpyHiveLocalDataSource extends Fake implements HiveLocalDataSource {
  bool? storedIsActivePremium;
  Object? errorToThrow;
  int setIsActivePremiumCalls = 0;

  @override
  bool? getIsActivePremium() => storedIsActivePremium;

  @override
  Future<void> setIsActivePremium(bool value) async {
    setIsActivePremiumCalls++;
    if (errorToThrow != null) {
      throw errorToThrow!;
    }
    storedIsActivePremium = value;
  }
}

class _FixedSubscriptionService extends SubscriptionService {
  _FixedSubscriptionService(super.ref, SubscriptionState initialState)
    : super(firestore: FakeFirebaseFirestore()) {
    state = initialState;
  }
}

void main() {
  test(
    'taskSyncServiceProvider skips setIsActivePremium when persisted value already matches',
    () async {
      final spyDataSource = _SpyHiveLocalDataSource()
        ..storedIsActivePremium = true;
      final errorHandler = ErrorHandler();
      final logger = AppLogger();

      final container = ProviderContainer(
        overrides: [
          firestoreProvider.overrideWithValue(FakeFirebaseFirestore()),
          hiveLocalDataSourceProvider.overrideWithValue(spyDataSource),
          authStateProvider.overrideWith((ref) => Stream.value(null)),
          subscriptionServiceProvider.overrideWith(
            (ref) => _FixedSubscriptionService(
              ref,
              const SubscriptionState(
                tier: SubscriptionTier.standard,
                isResolved: true,
              ),
            ),
          ),
          errorHandlerProvider.overrideWithValue(errorHandler),
          appLoggerProvider.overrideWithValue(logger),
        ],
      );
      addTearDown(container.dispose);

      container.read(taskSyncServiceProvider);
      await pumpEventQueue();

      expect(spyDataSource.setIsActivePremiumCalls, equals(0));
      expect(errorHandler.history, isEmpty);
    },
  );

  test(
    'taskSyncServiceProvider catches and reports errors from unawaited setIsActivePremium',
    () async {
      final spyDataSource = _SpyHiveLocalDataSource()
        ..storedIsActivePremium = false
        ..errorToThrow = const FileSystemException(
          'File closed',
          '/app_flutter/syncmetabox.hive',
        );
      final errorHandler = ErrorHandler();
      final logger = AppLogger();

      final container = ProviderContainer(
        overrides: [
          firestoreProvider.overrideWithValue(FakeFirebaseFirestore()),
          hiveLocalDataSourceProvider.overrideWithValue(spyDataSource),
          authStateProvider.overrideWith((ref) => Stream.value(null)),
          subscriptionServiceProvider.overrideWith(
            (ref) => _FixedSubscriptionService(
              ref,
              const SubscriptionState(
                tier: SubscriptionTier.standard,
                isResolved: true,
              ),
            ),
          ),
          errorHandlerProvider.overrideWithValue(errorHandler),
          appLoggerProvider.overrideWithValue(logger),
        ],
      );
      addTearDown(container.dispose);

      container.read(taskSyncServiceProvider);
      await pumpEventQueue();

      expect(spyDataSource.setIsActivePremiumCalls, equals(1));
      expect(errorHandler.history, hasLength(1));
      expect(errorHandler.history.single.error, isA<FileSystemException>());
      expect(
        logger.getEvents().any(
          (e) =>
              e.level == LogLevel.error &&
              e.category == 'hive' &&
              e.message.contains('isActivePremium'),
        ),
        isTrue,
      );
    },
  );
}
