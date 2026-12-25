import 'dart:async' show Completer, unawaited;
import 'dart:io' show Platform;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:firebase_remote_config/firebase_remote_config.dart';
import 'package:material_ui/material_ui.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:workmanager/workmanager.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'firebase_options_dev.dart' as dev;
import 'firebase_options_prod.dart' as prod;
import 'screens/home_screen.dart';
import 'screens/login_screen.dart';
import 'screens/oauth_consent_screen.dart';
import 'logic/app_logger.dart';
import 'logic/crashlytics_service.dart';
import 'logic/error_handler.dart';
import 'logic/auth_repository.dart';
import 'logic/fcm_push_service.dart';
import 'logic/unified_task_repository.dart';
import 'logic/task_sync_service.dart';
import 'logic/notification_service.dart';
import 'l10n/app_localizations.dart';
import 'logic/l10n_extension.dart';
import 'logic/hive_isolate_coordinator.dart';
import 'logic/hive_local_data_source.dart';
import 'logic/telemetry_service.dart';
import 'logic/remote_config_service.dart';
import 'logic/utils/app_version.dart';

AppLifecycleListener? _foregroundLifecycleListener;

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();

    // Never open Hive boxes in a background isolate while a live foreground UI
    // isolate is active in the same process—Hive's POSIX fcntl file lock is
    // per-process, so concurrent isolates corrupt/close each other's box FDs.
    if (await HiveIsolateCoordinator.isForegroundIsolateActive()) {
      return true;
    }

    var foregroundRequested = false;
    final cancelCompleter = Completer<void>();
    final acquired =
        await HiveIsolateCoordinator.tryAcquireBackgroundWorkerBusy(
          onForegroundRequested: () {
            foregroundRequested = true;
            if (!cancelCompleter.isCompleted) {
              cancelCompleter.complete();
            }
          },
        );
    if (!acquired) {
      return true;
    }

    if (foregroundRequested ||
        await HiveIsolateCoordinator.isForegroundIsolateActive()) {
      HiveIsolateCoordinator.clearBackgroundWorkerBusy();
      return true;
    }

    final hiveDataSource = HiveLocalDataSource();
    try {
      if (foregroundRequested) return true;
      await hiveDataSource.init();
      if (foregroundRequested) return true;

      final envName = hiveDataSource.getAppEnvironment();
      final isProd = envName == AppEnvironment.prod.name;
      AppConfig.environment = isProd ? AppEnvironment.prod : AppEnvironment.dev;

      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp(
          options: isProd
              ? prod.DefaultFirebaseOptions.currentPlatform
              : dev.DefaultFirebaseOptions.currentPlatform,
        );
      }
      if (foregroundRequested) return true;

      final currentUser = fb_auth.FirebaseAuth.instance.currentUser;
      if (currentUser != null && !foregroundRequested) {
        final isActivePremium = hiveDataSource.getIsActivePremium() ?? false;
        final syncService = TaskSyncService(
          firestore: FirebaseFirestore.instance,
          localDataSource: hiveDataSource,
          userId: currentUser.uid,
          isActivePremium: isActivePremium,
        );
        final notificationService = PlatformNotificationService(
          registerBackgroundCallback: false,
          requestPermissions: false,
        );
        final repo = UnifiedTaskRepository(
          localDataSource: hiveDataSource,
          syncService: syncService,
          userId: currentUser.uid,
          firestore: FirebaseFirestore.instance,
          notificationService: notificationService,
        );
        try {
          if (!foregroundRequested) {
            await repo.triggerMissedPolicyProcessing(
              evaluateFamilyTasks: false,
            );
          }
          if (!foregroundRequested) {
            final syncFuture =
                () async {
                  await syncService.sync();
                  if (syncService.isSyncing) {
                    await syncService.isSyncingStream.firstWhere(
                      (syncing) => !syncing,
                    );
                  }
                }().catchError((Object e) {
                  debugPrint('Workmanager background sync error: $e');
                });
            await Future.any<void>([syncFuture, cancelCompleter.future]);
          }
        } finally {
          repo.dispose();
          syncService.dispose();
          await notificationService.dispose();
        }
      }
    } catch (e) {
      debugPrint('Workmanager background task error: $e');
    } finally {
      await hiveDataSource.dispose(closeBoxes: true);
      HiveIsolateCoordinator.clearBackgroundWorkerBusy();
    }

    return true;
  });
}

Future<void> main() async {
  await bootstrapApp(
    firebaseOptions: dev.DefaultFirebaseOptions.currentPlatform,
    environment: AppEnvironment.dev,
  );
}

Future<void> bootstrapApp({
  required FirebaseOptions firebaseOptions,
  required AppEnvironment environment,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: firebaseOptions);
    }
    if (kIsWeb) {
      FirebaseFirestore.instance.settings = const Settings(
        persistenceEnabled: false,
        webExperimentalAutoDetectLongPolling: true,
      );
    } else {
      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
    }
  } catch (e) {
    debugPrint("Firebase initialization error: $e");
  }

  AppConfig.environment = environment;

  HiveIsolateCoordinator.registerForegroundIsolate();
  if (!kIsWeb) {
    _foregroundLifecycleListener?.dispose();
    _foregroundLifecycleListener = AppLifecycleListener(
      onDetach: HiveIsolateCoordinator.unregisterForegroundIsolate,
      onResume: HiveIsolateCoordinator.registerForegroundIsolate,
    );
  }
  await HiveIsolateCoordinator.waitForBackgroundWorkerToFinish();

  final hiveDataSource = HiveLocalDataSource();
  try {
    await hiveDataSource.init();
    await hiveDataSource.setAppEnvironment(environment.name);
  } catch (e) {
    debugPrint("Hive initialization error: $e");
  }

  if (!kIsWeb) {
    Workmanager()
        .initialize(callbackDispatcher)
        .then((_) {
          Workmanager().registerPeriodicTask(
            "scheduler-periodic-task",
            "periodicEvaluationTask",
            frequency: const Duration(minutes: 15),
            existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
          );
        })
        .catchError((e) {
          debugPrint("Workmanager initialization error: $e");
        });
  }

  final settings = hiveDataSource.getSettings();

  unawaited(() async {
    try {
      final launchCount = await hiveDataSource.incrementAppLaunchCount();
      final platform = kIsWeb ? 'web' : Platform.operatingSystem;
      final appVersion = AppVersion.current;

      if (Firebase.apps.isNotEmpty) {
        final telemetryService = FirebaseTelemetryService(
          analytics: FirebaseAnalytics.instance,
          enabled: settings.telemetryEnabled,
          defaultPlatform: platform,
          defaultAppVersion: appVersion,
        );
        await telemetryService.logAppLaunch(
          platform: platform,
          appVersion: appVersion,
          launchCount: launchCount,
        );

        final remoteConfigService = FirebaseRemoteConfigService(
          remoteConfig: FirebaseRemoteConfig.instance,
        );
        await remoteConfigService.initialize();
        await remoteConfigService.fetchAndActivate();
      }
    } catch (e) {
      debugPrint("Telemetry app launch error: $e");
    }
  }());

  mainCommon(hiveDataSource);
}

void setupGlobalErrorHandlers(ProviderContainer container) {
  FlutterError.onError = (errorDetails) {
    container
        .read(crashlyticsServiceProvider)
        .recordFlutterFatalError(errorDetails);
    FlutterError.presentError(errorDetails);
  };

  PlatformDispatcher.instance.onError = (error, stack) {
    container
        .read(crashlyticsServiceProvider)
        .recordError(error, stack, fatal: true);
    return true;
  };
}

void mainCommon(
  HiveLocalDataSource hiveDataSource, [
  ProviderContainer? container,
]) {
  final providerContainer =
      container ??
      ProviderContainer(
        overrides: [
          hiveLocalDataSourceProvider.overrideWithValue(hiveDataSource),
        ],
      );

  hiveDataSource.attachObservability(
    errorHandler: providerContainer.read(errorHandlerProvider),
    logger: providerContainer.read(appLoggerProvider),
  );

  setupGlobalErrorHandlers(providerContainer);

  runApp(
    UncontrolledProviderScope(
      container: providerContainer,
      child: const MyApp(),
    ),
  );
}

class MyApp extends ConsumerWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(authStateProvider).value;

    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        final ColorScheme lightScheme;
        final ColorScheme darkScheme;

        if (lightDynamic != null && darkDynamic != null) {
          lightScheme = lightDynamic;
          darkScheme = darkDynamic;
        } else {
          lightScheme = ColorScheme.fromSeed(
            seedColor: const Color(0xFFffd9f6),
          );
          darkScheme = ColorScheme.fromSeed(
            seedColor: const Color(0xFFffd9f6),
            brightness: Brightness.dark,
          );
        }

        final initialRouteUri = Uri.tryParse(
          PlatformDispatcher.instance.defaultRouteName,
        );
        final isInitialOAuthConsent =
            initialRouteUri?.path == '/oauth/consent' ||
            (kIsWeb && Uri.base.path == '/oauth/consent');

        Uri resolveConsentUri(String? routeName) {
          final routeUri = Uri.tryParse(routeName ?? '/');
          if (routeUri != null &&
              routeUri.path == '/oauth/consent' &&
              routeUri.queryParameters.isNotEmpty) {
            return routeUri;
          }
          if (kIsWeb && Uri.base.path == '/oauth/consent') {
            return Uri.base;
          }
          return routeUri ?? Uri.parse('/oauth/consent');
        }

        return MaterialApp(
          key: ValueKey(isInitialOAuthConsent ? 'oauth_consent' : user == null),
          title: 'Nothing Ever Happens',
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: ThemeData(colorScheme: lightScheme, useMaterial3: true),
          darkTheme: ThemeData(colorScheme: darkScheme, useMaterial3: true),
          themeMode: ThemeMode.system,
          onGenerateInitialRoutes: (initialRoute) {
            final parsed = Uri.tryParse(initialRoute);
            if (isInitialOAuthConsent || parsed?.path == '/oauth/consent') {
              final effectiveUri = resolveConsentUri(initialRoute);
              return [
                MaterialPageRoute(
                  settings: RouteSettings(name: effectiveUri.toString()),
                  builder: (context) =>
                      OAuthConsentScreen(consentUri: effectiveUri),
                ),
              ];
            }
            return [
              MaterialPageRoute(
                settings: RouteSettings(name: initialRoute),
                builder: (context) =>
                    user == null ? const LoginScreen() : const HomeScreen(),
              ),
            ];
          },
          onGenerateRoute: (settings) {
            final routeUri = Uri.tryParse(settings.name ?? '/');
            if (routeUri?.path == '/oauth/consent' ||
                (isInitialOAuthConsent &&
                    (settings.name == null || settings.name == '/'))) {
              final effectiveUri = resolveConsentUri(settings.name);
              return MaterialPageRoute(
                settings: settings,
                builder: (context) =>
                    OAuthConsentScreen(consentUri: effectiveUri),
              );
            }
            return MaterialPageRoute(
              settings: settings,
              builder: (context) =>
                  user == null ? const LoginScreen() : const HomeScreen(),
            );
          },
        );
      },
    );
  }
}

enum AppEnvironment { dev, prod }

class AppConfig {
  static AppEnvironment environment = AppEnvironment.dev;

  /// Resets [environment] to its default ([AppEnvironment.dev]).
  @visibleForTesting
  static void reset() => environment = AppEnvironment.dev;
}
