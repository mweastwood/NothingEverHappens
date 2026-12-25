import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logic/app_clock.dart';
import '../logic/app_logger.dart';
import '../logic/app_state_exporter.dart';
import '../logic/error_handler.dart';

import '../logic/l10n_extension.dart';
import '../logic/task_repository.dart';
import '../logic/user_settings.dart';
import '../logic/user_settings_repository.dart';
import '../widgets/debug_state_share_helper.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/time_blocks_editor_sheet.dart';
import 'connected_apps_screen.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  final _formKey = GlobalKey<FormState>();
  final _hoursController = TextEditingController();
  bool _isSaving = false;
  bool _isResetting = false;
  bool _isInitialized = false;
  bool _showLastSpawnedDate = false;
  FirstDayOfWeek _firstDayOfWeek = FirstDayOfWeek.sunday;
  bool _telemetryEnabled = true;
  bool _crashReportingEnabled = true;

  @override
  void dispose() {
    _hoursController.dispose();
    super.dispose();
  }

  Future<void> _confirmAndResetLocalData() async {
    final l10n = context.l10n;
    final shouldReset = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.resetLocalDataConfirmationTitle),
        content: Text(l10n.resetLocalDataConfirmationMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(
              MaterialLocalizations.of(dialogContext).cancelButtonLabel,
            ),
          ),
          FilledButton(
            key: const Key('confirm_reset_local_data_button'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.resetLocalDataButton),
          ),
        ],
      ),
    );

    if (shouldReset == true && mounted) {
      setState(() {
        _isResetting = true;
      });

      try {
        final taskRepo = ref.read(taskRepositoryProvider);
        if (taskRepo != null) {
          await taskRepo.resetLocalDataAndResync();
        }
        if (mounted) {
          AppSnackBar.show(context, content: Text(l10n.resetLocalDataSuccess));
        }
      } catch (e, stackTrace) {
        if (mounted) {
          final errorHandler = ref.read(errorHandlerProvider);
          final report = errorHandler.report(e, stackTrace: stackTrace);
          errorHandler.showErrorDialog(context, report);
        }
      } finally {
        if (mounted) {
          setState(() {
            _isResetting = false;
          });
        }
      }
    }
  }

  Future<void> _saveSettings(
    UserSettingsRepository repository,
    UserSettings currentSettings,
  ) async {
    if (_formKey.currentState!.validate()) {
      final l10n = context.l10n;
      setState(() {
        _isSaving = true;
      });

      try {
        final hours = double.parse(_hoursController.text.trim());
        final updatedSettings = currentSettings.copyWith(
          hoursAvailable: hours,
          showLastSpawnedDate: _showLastSpawnedDate,
          firstDayOfWeek: _firstDayOfWeek,
          telemetryEnabled: _telemetryEnabled,
          crashReportingEnabled: _crashReportingEnabled,
        );

        await repository
            .updateSettings(updatedSettings)
            .timeout(
              const Duration(seconds: 10),
              onTimeout: () => throw Exception(l10n.saveTimeoutError),
            );

        if (mounted) {
          AppSnackBar.show(
            context,
            content: Text(context.l10n.settingsSavedSuccessfully),
          );
        }
      } catch (e, stackTrace) {
        if (mounted) {
          final errorHandler = ref.read(errorHandlerProvider);
          final report = errorHandler.report(e, stackTrace: stackTrace);
          errorHandler.showErrorDialog(context, report);
        }
      } finally {
        if (mounted) {
          setState(() {
            _isSaving = false;
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final settingsRepository = ref.watch(userSettingsRepositoryProvider);

    if (settingsRepository == null) {
      return Scaffold(
        appBar: AppBar(title: Text(context.l10n.settingsTitle)),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.settingsTitle)),
      body: StreamBuilder<UserSettings>(
        stream: settingsRepository.getSettings(),
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: Text('${context.l10n.errorOccurred}: ${snapshot.error}'),
            );
          }

          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }

          final settings = snapshot.data!;
          if (!_isInitialized) {
            _hoursController.text = settings.hoursAvailable.toString();
            _showLastSpawnedDate = settings.showLastSpawnedDate;
            _firstDayOfWeek = settings.firstDayOfWeek;
            _telemetryEnabled = settings.telemetryEnabled;
            _crashReportingEnabled = settings.crashReportingEnabled;
            _isInitialized = true;
          }

          return Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.all(16.0),
              children: [
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.schedule_outlined, size: 28),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                context.l10n.hoursAvailableLabel,
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        TextFormField(
                          key: const Key('hours_available_field'),
                          controller: _hoursController,
                          decoration: InputDecoration(
                            labelText: context.l10n.hoursAvailableLabel,
                            helperText: context.l10n.hoursAvailableHelper,
                            border: const OutlineInputBorder(),
                            suffixText: context.l10n.hoursSuffix,
                          ),
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return context.l10n.hoursAvailableValidationError;
                            }
                            final val = double.tryParse(value.trim());
                            if (val == null || val < 0 || val > 24) {
                              return context.l10n.hoursAvailableValidationError;
                            }
                            return null;
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  key: const Key('protected_time_blocks_card'),
                  child: Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(
                              Icons.event_available_outlined,
                              size: 28,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                context.l10n.protectedBlocksSectionTitle,
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          context.l10n.protectedBlocksSectionHelper,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                        ),
                        const SizedBox(height: 8),
                        Builder(
                          builder: (context) {
                            final activeBlocks =
                                settings.timeBlocks
                                    ?.where((b) => b.enabled)
                                    .toList() ??
                                const [];
                            final usableHours = settings
                                .getEffectiveCapacityHoursForDate(AppClock.now)
                                .toStringAsFixed(1);
                            final bufferPercent =
                                (settings.planningBufferRatio * 100).round();
                            return Text(
                              activeBlocks.isEmpty
                                  ? context.l10n.protectedBlocksNotConfigured(
                                      usableHours,
                                    )
                                  : context.l10n.protectedBlocksActiveSummary(
                                      activeBlocks.length,
                                      usableHours,
                                      bufferPercent,
                                    ),
                              key: const Key('protected_time_blocks_summary'),
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.primary,
                                    fontWeight: FontWeight.w600,
                                  ),
                            );
                          },
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              key: const Key('configure_time_blocks_button'),
                              onPressed: () => TimeBlocksEditorSheet.show(
                                context,
                                settings: settings,
                              ),
                              icon: const Icon(Icons.tune, size: 18),
                              label: Text(
                                context.l10n.configureTimeBlocksButton,
                              ),
                            ),
                            if (!settings.hasConfiguredTimeBlocks)
                              OutlinedButton.icon(
                                key: const Key('quick_starter_schedule_button'),
                                onPressed: () async {
                                  await settingsRepository.updateSettings(
                                    settings.copyWith(
                                      timeBlocks:
                                          DailyTimeBlock.defaultBlocks(),
                                    ),
                                  );
                                  if (context.mounted) {
                                    AppSnackBar.show(
                                      context,
                                      content: Text(
                                        context.l10n.settingsSavedSuccessfully,
                                      ),
                                    );
                                  }
                                },
                                icon: const Icon(Icons.auto_fix_high, size: 18),
                                label: Text(
                                  context.l10n.useStarterScheduleButton,
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.calendar_month_outlined, size: 28),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    context.l10n.firstDayOfWeekLabel,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleMedium,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    context.l10n.firstDayOfWeekHelper,
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(
                                          color: Theme.of(
                                            context,
                                          ).colorScheme.onSurfaceVariant,
                                        ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<FirstDayOfWeek>(
                            key: const Key(
                              'first_day_of_week_segmented_button',
                            ),
                            segments: [
                              ButtonSegment<FirstDayOfWeek>(
                                value: FirstDayOfWeek.sunday,
                                label: Text(
                                  context.l10n.weekdaySunday,
                                  key: const Key(
                                    'first_day_of_week_sunday_option',
                                  ),
                                ),
                                icon: const Icon(Icons.calendar_today_outlined),
                              ),
                              ButtonSegment<FirstDayOfWeek>(
                                value: FirstDayOfWeek.monday,
                                label: Text(
                                  context.l10n.weekdayMonday,
                                  key: const Key(
                                    'first_day_of_week_monday_option',
                                  ),
                                ),
                                icon: const Icon(
                                  Icons.calendar_view_week_outlined,
                                ),
                              ),
                            ],
                            selected: {_firstDayOfWeek},
                            onSelectionChanged: (newSelection) {
                              setState(() {
                                _firstDayOfWeek = newSelection.first;
                              });
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: SwitchListTile(
                    key: const Key('show_last_spawned_date_switch'),
                    title: Text(context.l10n.showLastSpawnedDateLabel),
                    subtitle: Text(context.l10n.showLastSpawnedDateHelper),
                    value: _showLastSpawnedDate,
                    onChanged: (val) {
                      setState(() {
                        _showLastSpawnedDate = val;
                      });
                    },
                    secondary: const Icon(Icons.bug_report_outlined, size: 28),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: SwitchListTile(
                    key: const Key('telemetry_opt_out_switch'),
                    title: Text(context.l10n.telemetrySettingTitle),
                    subtitle: Text(context.l10n.telemetrySettingSubtitle),
                    value: _telemetryEnabled,
                    onChanged: (val) {
                      setState(() {
                        _telemetryEnabled = val;
                      });
                      final parsedHours = double.tryParse(
                        _hoursController.text.trim(),
                      );
                      final validHours =
                          (parsedHours != null &&
                              parsedHours >= 0 &&
                              parsedHours <= 24)
                          ? parsedHours
                          : settings.hoursAvailable;
                      final updated = settings.copyWith(
                        hoursAvailable: validHours,
                        showLastSpawnedDate: _showLastSpawnedDate,
                        firstDayOfWeek: _firstDayOfWeek,
                        telemetryEnabled: val,
                        crashReportingEnabled: _crashReportingEnabled,
                      );
                      settingsRepository.updateSettings(updated);
                    },
                    secondary: const Icon(Icons.analytics_outlined, size: 28),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: SwitchListTile(
                    key: const Key('crash_reporting_toggle'),
                    title: Text(context.l10n.crashReportingSettingTitle),
                    subtitle: Text(context.l10n.crashReportingSettingSubtitle),
                    value: _crashReportingEnabled,
                    onChanged: (val) {
                      setState(() {
                        _crashReportingEnabled = val;
                      });
                      final parsedHours = double.tryParse(
                        _hoursController.text.trim(),
                      );
                      final validHours =
                          (parsedHours != null &&
                              parsedHours >= 0 &&
                              parsedHours <= 24)
                          ? parsedHours
                          : settings.hoursAvailable;
                      final updated = settings.copyWith(
                        hoursAvailable: validHours,
                        showLastSpawnedDate: _showLastSpawnedDate,
                        firstDayOfWeek: _firstDayOfWeek,
                        telemetryEnabled: _telemetryEnabled,
                        crashReportingEnabled: val,
                      );
                      settingsRepository.updateSettings(updated);
                    },
                    secondary: const Icon(Icons.bug_report_outlined, size: 28),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.bug_report_outlined, size: 28),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                context.l10n.debugDiagnosticsSectionTitle,
                                style: Theme.of(context).textTheme.titleMedium,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          context.l10n.debugDiagnosticsSectionHelper,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.grey,
                          ),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          key: const Key('export_debug_state_button'),
                          onPressed: () {
                            DebugStateShareHelper.shareDebugState(
                              context,
                              exporter: ref.read(appStateExporterProvider),
                              errorHandler: ref.read(errorHandlerProvider),
                              logger: ref.read(appLoggerProvider),
                            );
                          },
                          icon: const Icon(Icons.ios_share),
                          label: Text(context.l10n.exportDebugStateButton),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Builder(
                  builder: (context) {
                    final hasSuspectedStaleData =
                        ref.watch(hasSuspectedStaleDataProvider).value ?? false;
                    return Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16.0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  hasSuspectedStaleData
                                      ? Icons.sync_problem_outlined
                                      : Icons.sync_outlined,
                                  size: 28,
                                  color: hasSuspectedStaleData
                                      ? Theme.of(context).colorScheme.error
                                      : null,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    context.l10n.dataSyncSectionTitle,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleMedium,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(
                              hasSuspectedStaleData
                                  ? context.l10n.staleDataDetectedWarning
                                  : context.l10n.dataSyncHealthyHelper,
                              style: TextStyle(
                                fontSize: 12,
                                color: hasSuspectedStaleData
                                    ? Theme.of(context).colorScheme.error
                                    : Colors.grey,
                              ),
                            ),
                            const SizedBox(height: 12),
                            FilledButton.tonalIcon(
                              key: const Key('reset_local_data_button'),
                              onPressed: hasSuspectedStaleData && !_isResetting
                                  ? _confirmAndResetLocalData
                                  : null,
                              icon: _isResetting
                                  ? const SizedBox(
                                      height: 18,
                                      width: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.refresh),
                              label: Text(context.l10n.resetLocalDataButton),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),

                const SizedBox(height: 24),
                ElevatedButton.icon(
                  key: const Key('save_settings_button'),
                  onPressed: _isSaving
                      ? null
                      : () => _saveSettings(settingsRepository, settings),
                  icon: _isSaving
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                  label: Text(context.l10n.saveButton),
                ),
                const SizedBox(height: 24),
                Card(
                  child: ListTile(
                    key: const Key('open_connected_apps_tile'),
                    leading: const Icon(Icons.auto_awesome_outlined, size: 28),
                    title: const Text('AI & Connected Apps (MCP)'),
                    subtitle: const Text(
                      'Link Gemini Connected Apps, manage OAuth sessions, or create scoped CLI tokens',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const ConnectedAppsScreen(),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
