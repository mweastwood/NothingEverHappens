import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/app_clock.dart';
import '../logic/auth_repository.dart';
import '../logic/civil_day.dart';
import '../logic/day_plan_provider.dart';
import '../logic/day_plan_solver.dart';
import '../logic/family.dart';
import '../logic/family_repository.dart';
import '../logic/l10n_extension.dart';
import '../logic/notification_service.dart';
import '../logic/partner_help_client.dart';
import '../logic/task_repository.dart';
import '../logic/task_schedule.dart';
import '../logic/user_settings.dart';
import '../logic/user_settings_repository.dart';
import 'app_snackbar.dart';
import 'ask_partner_help_sheet.dart';
import 'day_plan_proposal_sheet.dart';
import 'time_blocks_editor_sheet.dart';

/// Quick presets available inside [RunningBehindSheet].
enum RunningBehindPreset { plus30, plus60, busyUntil, lowEnergy }

/// Confirm-first live replan bottom sheet ("I'm Running Behind").
///
/// Allows the user to select `+30 min`, `+1 hour`, `Busy until [time]`, or
/// `Low Energy` (clear non-essentials), previews every proposed shift, punt,
/// skip, soft-Fun borrow, or overbooked conflict before mutating anything, and
/// provides a 1-tap Undo SnackBar that restores both tasks and reminders.
class RunningBehindSheet extends ConsumerStatefulWidget {
  final int initialDelayMinutes;
  final String? sourceTaskTitle;

  const RunningBehindSheet({
    super.key,
    this.initialDelayMinutes = 30,
    this.sourceTaskTitle,
  });

  static bool _isSheetOpen = false;

  static Future<void> show(
    BuildContext context, {
    int initialDelayMinutes = 30,
    String? sourceTaskTitle,
  }) async {
    if (_isSheetOpen) return;
    _isSheetOpen = true;
    final theme = Theme.of(context);
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: theme.colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (_) => RunningBehindSheet(
          initialDelayMinutes: initialDelayMinutes,
          sourceTaskTitle: sourceTaskTitle,
        ),
      );
    } finally {
      _isSheetOpen = false;
    }
  }

  @override
  ConsumerState<RunningBehindSheet> createState() => _RunningBehindSheetState();
}

class _RunningBehindSheetState extends ConsumerState<RunningBehindSheet> {
  late final DateTime _anchorNow;
  late RunningBehindPreset _preset;
  int? _busyUntilMinute;
  final Set<String> _deselectedIds = {};
  bool _isApplying = false;

  @override
  void initState() {
    super.initState();
    _anchorNow = AppClock.now;
    _preset = widget.initialDelayMinutes >= 60
        ? RunningBehindPreset.plus60
        : RunningBehindPreset.plus30;
  }

  @override
  void dispose() {
    RunningBehindSheet._isSheetOpen = false;
    super.dispose();
  }

  int get _nowMinuteOfDay => _anchorNow.hour * 60 + _anchorNow.minute;

  int _defaultBusyUntilMinute() {
    final nowMin = _nowMinuteOfDay.clamp(0, 1439);
    final raw = (nowMin + 90).clamp(nowMin, 1439);
    // Round up to the nearest 15-minute mark without exceeding 23:59 (1439).
    final rounded = ((raw + 14) ~/ 15) * 15;
    return rounded.clamp(nowMin, 1439);
  }

  Future<void> _selectBusyUntil(BuildContext context) async {
    final initialMin = _busyUntilMinute ?? _defaultBusyUntilMinute();
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: initialMin ~/ 60, minute: initialMin % 60),
    );
    if (!mounted || picked == null) return;
    final pickedMin = picked.hour * 60 + picked.minute;
    setState(() {
      _busyUntilMinute = pickedMin < _nowMinuteOfDay
          ? _nowMinuteOfDay
          : pickedMin;
      _preset = RunningBehindPreset.busyUntil;
      _deselectedIds.clear();
    });
  }

  void _selectPreset(RunningBehindPreset preset) {
    if (preset == RunningBehindPreset.busyUntil) {
      _selectBusyUntil(context);
      return;
    }
    setState(() {
      _preset = preset;
      _deselectedIds.clear();
    });
  }

  List<DayPlanChange> _actionableChanges(DayPlanProposal proposal) => proposal
      .changes
      .where((c) => c.type != DayPlanChangeType.overbookedConflict)
      .toList(growable: false);

  Future<void> _applySelected(
    DayPlanProposal proposal,
    Map<String, TaskSchedule> schedulesById,
  ) async {
    final repo = ref.read(taskRepositoryProvider);
    if (repo == null) return;
    final userId = ref.read(authStateProvider).value?.uid;
    NotificationService? notificationService;
    try {
      notificationService = ref.read(notificationServiceProvider);
    } catch (_) {}

    final toApply = _actionableChanges(
      proposal,
    ).where((c) => !_deselectedIds.contains(c.id)).toList();
    if (toApply.isEmpty) {
      Navigator.of(context).pop();
      return;
    }

    setState(() => _isApplying = true);
    try {
      final snapshots = await DayPlanApplier.applyChanges(
        repository: repo,
        changes: toApply,
        notificationService: notificationService,
        schedulesById: schedulesById,
        userId: userId,
      );
      if (!mounted) return;
      final l10n = context.l10n;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.of(context).pop();
      messenger.showSnackBar(
        SnackBar(
          content: Text(l10n.dayPlanAppliedSnackbar(snapshots.length)),
          action: SnackBarAction(
            label: l10n.dayPlanUndoAction,
            onPressed: () async {
              try {
                await DayPlanApplier.undoChanges(
                  repository: repo,
                  previousSnapshots: snapshots,
                  notificationService: notificationService,
                  schedulesById: schedulesById,
                  userId: userId,
                );
                messenger.showSnackBar(
                  SnackBar(content: Text(l10n.dayPlanUndoneSnackbar)),
                );
              } catch (e) {
                messenger.showSnackBar(
                  SnackBar(content: Text('${l10n.errorOccurred}: $e')),
                );
              }
            },
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        AppSnackBar.show(
          context,
          content: Text('${context.l10n.errorOccurred}: $e'),
        );
      }
    } finally {
      if (mounted) setState(() => _isApplying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;

    final settings =
        ref.watch(userSettingsProvider).value ??
        const UserSettings(hoursAvailable: 8.0);
    final instances = ref.watch(taskInstancesProvider).value ?? const [];
    final schedules = ref.watch(taskSchedulesProvider).value ?? const [];
    final currentUserId = ref.watch(authStateProvider).value?.uid;
    final schedulesById = <String, TaskSchedule>{
      for (final s in schedules) s.id: s,
    };

    final today = CivilDay.fromDateTime(_anchorNow);
    final int delayMinutes = switch (_preset) {
      RunningBehindPreset.plus30 => 30,
      RunningBehindPreset.plus60 => 60,
      RunningBehindPreset.busyUntil => 0,
      RunningBehindPreset.lowEnergy => 0,
    };

    final plan = computeRunningBehindPlan(
      day: today,
      nowMinuteOfDay: _nowMinuteOfDay,
      delayMinutes: delayMinutes,
      busyUntilMinute: _preset == RunningBehindPreset.busyUntil
          ? (_busyUntilMinute ?? _defaultBusyUntilMinute())
          : null,
      clearNonEssentials: _preset == RunningBehindPreset.lowEnergy,
      instances: instances,
      schedulesById: schedulesById,
      settings: settings,
      currentUserId: currentUserId,
    );
    final proposal = plan.proposal;
    final actionable = _actionableChanges(proposal);
    final selectedCount = actionable
        .where((c) => !_deselectedIds.contains(c.id))
        .length;

    final busyUntilLabel = _busyUntilMinute != null
        ? l10n.runningBehindPresetBusyUntil(
            TimeBlockVisuals.formatMinute(context, _busyUntilMinute!),
          )
        : l10n.runningBehindPresetBusyUntilUnset;

    return DraggableScrollableSheet(
      initialChildSize: 0.78,
      minChildSize: 0.48,
      maxChildSize: 0.94,
      expand: false,
      builder: (context, scrollController) {
        return Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: theme.colorScheme.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.schedule_send_outlined,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          l10n.runningBehindSheetTitle,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.runningBehindSheetSubtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (widget.sourceTaskTitle != null &&
                      widget.sourceTaskTitle!.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      l10n.runningBehindTriggeredFromTask(
                        widget.sourceTaskTitle!,
                      ),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ChoiceChip(
                        key: const Key('running_behind_preset_plus30'),
                        label: Text(l10n.runningBehindPresetPlus30),
                        selected: _preset == RunningBehindPreset.plus30,
                        onSelected: (_) =>
                            _selectPreset(RunningBehindPreset.plus30),
                      ),
                      ChoiceChip(
                        key: const Key('running_behind_preset_plus60'),
                        label: Text(l10n.runningBehindPresetPlus1Hour),
                        selected: _preset == RunningBehindPreset.plus60,
                        onSelected: (_) =>
                            _selectPreset(RunningBehindPreset.plus60),
                      ),
                      ChoiceChip(
                        key: const Key('running_behind_preset_busy_until'),
                        label: Text(busyUntilLabel),
                        selected: _preset == RunningBehindPreset.busyUntil,
                        onSelected: (_) =>
                            _selectPreset(RunningBehindPreset.busyUntil),
                      ),
                      ChoiceChip(
                        key: const Key('running_behind_preset_low_energy'),
                        avatar: const Icon(Icons.battery_2_bar, size: 16),
                        label: Text(l10n.runningBehindPresetLowEnergy),
                        selected: _preset == RunningBehindPreset.lowEnergy,
                        onSelected: (_) =>
                            _selectPreset(RunningBehindPreset.lowEnergy),
                      ),
                    ],
                  ),
                  if (_preset == RunningBehindPreset.lowEnergy) ...[
                    const SizedBox(height: 8),
                    Text(
                      l10n.runningBehindClearNonEssentialsNotice,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontStyle: FontStyle.italic,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: proposal.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.check_circle_outline,
                              size: 44,
                              color: theme.colorScheme.primary,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              l10n.runningBehindNoChangesTitle,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              l10n.runningBehindNoChangesSubtitle,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView(
                      controller: scrollController,
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      children: [
                        if (proposal.funBorrows.isNotEmpty) ...[
                          _buildSectionHeader(
                            theme,
                            icon: Icons.celebration_outlined,
                            color: Colors.amber.shade800,
                            title: l10n.dayPlanSectionFunBorrows,
                          ),
                          for (final change in proposal.funBorrows)
                            _buildSelectableChangeTile(
                              theme,
                              change,
                              accentColor: Colors.amber.shade800,
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (proposal.punts.isNotEmpty) ...[
                          _buildSectionHeader(
                            theme,
                            icon: Icons.event_repeat_outlined,
                            color: theme.colorScheme.primary,
                            title: l10n.dayPlanSectionPunts,
                          ),
                          for (final change in proposal.punts)
                            _buildSelectableChangeTile(
                              theme,
                              change,
                              accentColor: theme.colorScheme.primary,
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (proposal.skips.isNotEmpty) ...[
                          _buildSectionHeader(
                            theme,
                            icon: Icons.skip_next_outlined,
                            color: theme.colorScheme.secondary,
                            title: l10n.dayPlanSectionSkips,
                          ),
                          for (final change in proposal.skips)
                            _buildSelectableChangeTile(
                              theme,
                              change,
                              accentColor: theme.colorScheme.secondary,
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (proposal.shifts.isNotEmpty) ...[
                          _buildSectionHeader(
                            theme,
                            icon: Icons.schedule_outlined,
                            color: theme.colorScheme.tertiary,
                            title: l10n.dayPlanSectionShifts,
                          ),
                          for (final change in proposal.shifts)
                            _buildSelectableChangeTile(
                              theme,
                              change,
                              accentColor: theme.colorScheme.tertiary,
                            ),
                          const SizedBox(height: 12),
                        ],
                        if (proposal.conflicts.isNotEmpty) ...[
                          _buildSectionHeader(
                            theme,
                            icon: Icons.warning_amber_rounded,
                            color: theme.colorScheme.error,
                            title: l10n.dayPlanSectionConflicts,
                          ),
                          for (final change in proposal.conflicts)
                            _buildConflictCard(
                              context,
                              theme,
                              change,
                              schedulesById: schedulesById,
                              currentUserId: currentUserId,
                            ),
                        ],
                      ],
                    ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('running_behind_dismiss_button'),
                      onPressed: _isApplying
                          ? null
                          : () => Navigator.of(context).pop(),
                      child: Text(l10n.dayPlanDismissButton),
                    ),
                  ),
                  if (actionable.isNotEmpty) ...[
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        key: const Key('running_behind_apply_button'),
                        onPressed: (_isApplying || selectedCount == 0)
                            ? null
                            : () => _applySelected(proposal, schedulesById),
                        icon: _isApplying
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.check, size: 18),
                        label: Text(
                          l10n.dayPlanApplySelectedButton(selectedCount),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSectionHeader(
    ThemeData theme, {
    required IconData icon,
    required Color color,
    required String title,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, left: 4),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 6),
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectableChangeTile(
    ThemeData theme,
    DayPlanChange change, {
    required Color accentColor,
  }) {
    final checked = !_deselectedIds.contains(change.id);
    return Card(
      key: Key('running_behind_change_${change.id}'),
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: checked
              ? accentColor.withValues(alpha: 0.45)
              : theme.colorScheme.outlineVariant,
        ),
      ),
      child: CheckboxListTile(
        value: checked,
        onChanged: (val) {
          setState(() {
            if (val == true) {
              _deselectedIds.remove(change.id);
            } else {
              _deselectedIds.add(change.id);
            }
          });
        },
        title: Text(
          change.instance.title,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(localizedDayPlanChangeReason(context, change)),
        controlAffinity: ListTileControlAffinity.leading,
      ),
    );
  }

  Widget _buildConflictCard(
    BuildContext context,
    ThemeData theme,
    DayPlanChange change, {
    required Map<String, TaskSchedule> schedulesById,
    required String? currentUserId,
  }) {
    final familyId = ref.watch(familyProfileStreamProvider).value?.familyId;
    final Family? family = (familyId != null && familyId.isNotEmpty)
        ? ref.watch(familyStreamProvider(familyId)).value
        : null;
    final hasPartner =
        family != null &&
        currentUserId != null &&
        family.members.values.any((m) => m.userId != currentUserId);

    return Card(
      key: Key('running_behind_conflict_${change.instance.id}'),
      color: theme.colorScheme.errorContainer.withValues(alpha: 0.45),
      margin: const EdgeInsets.only(bottom: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(Icons.error_outline, color: theme.colorScheme.error),
            title: Text(
              change.instance.title,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(localizedDayPlanChangeReason(context, change)),
          ),
          if (hasPartner)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  key: Key('running_behind_ask_partner_${change.instance.id}'),
                  icon: const Icon(Icons.handshake_outlined, size: 18),
                  label: Text(context.l10n.askPartnerButton),
                  onPressed: () {
                    AskPartnerHelpSheet.show(
                      context,
                      familyId: family.id,
                      familyMembers: family.members.values.toList(),
                      currentUserId: currentUserId,
                      instance: change.instance,
                      schedule: schedulesById[change.instance.scheduleId],
                      initialReason: _preset == RunningBehindPreset.lowEnergy
                          ? PartnerHelpReason.lowEnergy
                          : PartnerHelpReason.runningBehind,
                    );
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }
}
