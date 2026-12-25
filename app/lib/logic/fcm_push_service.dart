import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import 'app_clock.dart';
import 'auth_repository.dart';
import 'firestore_paths.dart';
import 'hive_local_data_source.dart';
import 'notification_service.dart';
import 'task_repository.dart';

/// Top-level background entry point for Firebase Cloud Messaging.
///
/// Renders actionable Wear OS–bridged notifications for incoming
/// `partner_help_request` data pushes without touching Hive boxes.
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  // On Apple platforms, APNs already displays notifications that carry an
  // alert payload (with `partner_help_category` actions). Skip posting a
  // second local notification to avoid duplicates.
  final isApplePlatform =
      defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS;
  if (isApplePlatform && message.notification != null) {
    return;
  }

  final notificationService = PlatformNotificationService(
    registerBackgroundCallback: false,
    requestPermissions: false,
    useHiveTracking: false,
  );
  try {
    await FcmPushService.handleIncomingMessageData(
      message.data,
      notificationTitle: message.notification?.title,
      notificationBody: message.notification?.body,
      notificationService: notificationService,
    );
  } catch (e) {
    debugPrint('FCM background handler error: $e');
  } finally {
    await notificationService.dispose();
  }
}

/// Manages Firebase Cloud Messaging (FCM) device token registration under
/// `users/{uid}/devices/{deviceId}` and routes incoming partner-help push
/// notifications to [NotificationService].
class FcmPushService {
  final FirebaseFirestore? _firestore;
  final FirebaseMessaging? _messaging;
  final NotificationService? _notificationService;
  final HiveLocalDataSource? _localDataSource;
  final String? _userId;
  final String Function()? _resolveDeviceId;
  final bool _isWeb;

  StreamSubscription<String>? _tokenRefreshSub;
  StreamSubscription<RemoteMessage>? _onMessageSub;
  String? _registeredDeviceId;
  bool _isDisposed = false;
  bool _tokenRemoved = false;

  FcmPushService({
    FirebaseFirestore? firestore,
    FirebaseMessaging? messaging,
    NotificationService? notificationService,
    HiveLocalDataSource? localDataSource,
    String? userId,
    String Function()? resolveDeviceId,
    bool isWeb = kIsWeb,
  }) : _firestore = firestore,
       _messaging = messaging,
       _notificationService = notificationService,
       _localDataSource = localDataSource,
       _userId = userId,
       _resolveDeviceId = resolveDeviceId,
       _isWeb = isWeb;

  /// Pure, testable router for incoming FCM message data payloads.
  ///
  /// Returns `true` if a local notification was shown.
  static Future<bool> handleIncomingMessageData(
    Map<String, dynamic> data, {
    String? notificationTitle,
    String? notificationBody,
    required NotificationService notificationService,
  }) async {
    final type = data['type']?.toString() ?? '';
    final title = (data['title']?.toString().trim().isNotEmpty == true)
        ? data['title'].toString().trim()
        : (notificationTitle ?? '');
    final body = (data['body']?.toString().trim().isNotEmpty == true)
        ? data['body'].toString().trim()
        : (notificationBody ?? '');

    if (type == 'partner_help_request') {
      final requestId = data['requestId']?.toString().trim() ?? '';
      final familyId = data['familyId']?.toString().trim() ?? '';
      if (requestId.isEmpty || familyId.isEmpty) return false;
      final taskTitle = data['taskTitle']?.toString().trim();
      final requestedByName = data['requestedByName']?.toString().trim();
      final note = data['note']?.toString().trim();
      await notificationService.showPartnerHelpRequestNotification(
        requestId: requestId,
        familyId: familyId,
        title: title.isNotEmpty
            ? title
            : 'Help requested: ${taskTitle ?? 'Task'}',
        body: body.isNotEmpty
            ? body
            : '${requestedByName ?? 'Your partner'} asked for help',
        taskTitle: taskTitle,
        requestedByName: requestedByName,
        note: note,
      );
      return true;
    }

    if (type == 'partner_help_response') {
      final requestId = data['requestId']?.toString().trim() ?? '';
      if (title.isEmpty && body.isEmpty) return false;
      await notificationService.showPartnerHelpStatusNotification(
        requestId: requestId.isNotEmpty
            ? requestId
            : AppClock.now.millisecondsSinceEpoch.toString(),
        title: title.isNotEmpty ? title : 'Partner update',
        body: body,
      );
      return true;
    }

    return false;
  }

  /// Registers the current device's FCM token under `users/{uid}/devices/{deviceId}`
  /// and subscribes to token refresh + foreground message streams.
  Future<void> initialize() async {
    if (_isDisposed || _tokenRemoved || _isWeb) return;
    final uid = _userId;
    final messaging = _messaging;
    if (uid == null || uid.isEmpty || messaging == null) return;

    try {
      await messaging.requestPermission(alert: true, badge: true, sound: true);
      if (_isDisposed || _tokenRemoved) return;

      // Use classic FCM registration tokens for `firebase-admin/messaging`
      // `sendEachForMulticast` (FID registration is disabled by default on
      // Android/iOS without manifest/Info.plist opt-in).
      // ignore: deprecated_member_use
      final token = await messaging.getToken();
      if (!_isDisposed && !_tokenRemoved && token != null && token.isNotEmpty) {
        await saveDeviceToken(token);
      }

      if (_isDisposed || _tokenRemoved) return;

      _tokenRefreshSub?.cancel();
      // ignore: deprecated_member_use
      _tokenRefreshSub = messaging.onTokenRefresh.listen((newToken) {
        if (!_isDisposed && !_tokenRemoved && newToken.isNotEmpty) {
          unawaited(saveDeviceToken(newToken));
        }
      });

      _onMessageSub?.cancel();
      _onMessageSub = FirebaseMessaging.onMessage.listen((message) {
        if (_isDisposed || _tokenRemoved || _notificationService == null) {
          return;
        }
        unawaited(
          handleIncomingMessageData(
            message.data,
            notificationTitle: message.notification?.title,
            notificationBody: message.notification?.body,
            notificationService: _notificationService,
          ),
        );
      });
    } catch (e) {
      debugPrint('FcmPushService initialization error: $e');
    }
  }

  /// Persists [fcmToken] under `users/{uid}/devices/{deviceId}`.
  Future<void> saveDeviceToken(String fcmToken) async {
    final uid = _userId;
    final firestore = _firestore;
    final trimmed = fcmToken.trim();
    if (_isDisposed ||
        _tokenRemoved ||
        uid == null ||
        uid.isEmpty ||
        firestore == null ||
        trimmed.isEmpty) {
      return;
    }

    final deviceId = _registeredDeviceId ??= await _getOrCreateDeviceId();
    if (_isDisposed || _tokenRemoved) return;
    try {
      await firestore
          .collection(FirestorePaths.users)
          .doc(uid)
          .collection(FirestorePaths.devices)
          .doc(deviceId)
          .set({
            'fcmToken': trimmed,
            'platform': defaultTargetPlatform.name,
            'updatedAt': AppClock.now.toUtc().toIso8601String(),
          }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('FcmPushService failed to save device token: $e');
    }
  }

  /// Stops token refresh listeners and deletes this device's FCM token
  /// document (e.g. on sign-out) so logged-out devices stop receiving pushes.
  Future<void> removeDeviceToken() async {
    _tokenRemoved = true;
    _tokenRefreshSub?.cancel();
    _tokenRefreshSub = null;
    _onMessageSub?.cancel();
    _onMessageSub = null;

    final uid = _userId;
    final firestore = _firestore;
    final deviceId = _registeredDeviceId ?? _readPersistedDeviceId();
    if (uid == null ||
        uid.isEmpty ||
        firestore == null ||
        deviceId == null ||
        deviceId.isEmpty) {
      return;
    }
    try {
      await firestore
          .collection(FirestorePaths.users)
          .doc(uid)
          .collection(FirestorePaths.devices)
          .doc(deviceId)
          .delete();
    } catch (e) {
      debugPrint('FcmPushService failed to delete device token: $e');
    }
  }

  Future<String> _getOrCreateDeviceId() async {
    if (_resolveDeviceId != null) {
      return _resolveDeviceId();
    }
    final existing = _readPersistedDeviceId();
    if (existing != null && existing.isNotEmpty) return existing;
    final generated = const Uuid().v4();
    try {
      final ds = _localDataSource;
      if (ds != null) {
        await ds.setFcmDeviceId(generated);
      }
    } catch (_) {}
    return generated;
  }

  String? _readPersistedDeviceId() {
    try {
      return _localDataSource?.getFcmDeviceId();
    } catch (_) {
      return null;
    }
  }

  void dispose() {
    _isDisposed = true;
    _tokenRefreshSub?.cancel();
    _onMessageSub?.cancel();
  }
}

final Provider<FcmPushService> fcmPushServiceProvider =
    Provider<FcmPushService>((ref) {
      final firestore = ref.watch(firestoreProvider);
      final user = ref.watch(authStateProvider).value;
      final notificationService = ref.watch(notificationServiceProvider);
      HiveLocalDataSource? localDataSource;
      try {
        localDataSource = ref.watch(hiveLocalDataSourceProvider);
      } catch (_) {}

      FirebaseMessaging? messaging;
      if (!kIsWeb) {
        try {
          if (Firebase.apps.isNotEmpty) {
            messaging = FirebaseMessaging.instance;
          }
        } catch (_) {}
      }

      final service = FcmPushService(
        firestore: firestore,
        messaging: messaging,
        notificationService: notificationService,
        localDataSource: localDataSource,
        userId: user?.uid,
      );
      if (user != null && !kIsWeb && messaging != null) {
        unawaited(service.initialize());
      }
      ref.onDispose(service.dispose);
      return service;
    });
