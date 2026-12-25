import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/auth_repository.dart';
import '../logic/day_plan_provider.dart';
import '../logic/day_plan_solver.dart';
import '../logic/family.dart';
import '../logic/family_repository.dart';
import '../logic/l10n_extension.dart';
import '../logic/notification_service.dart';
import '../logic/partner_help_client.dart';
import '../logic/task_repository.dart';
import '../logic/task_schedule.dart';
import 'app_snackbar.dart';
import 'ask_partner_help_sheet.dart';
import 'time_blocks_editor_sheet.dart';

/// Returns a localized user-facing explanation for a [DayPlanChange].
String localizedDayPlanChangeReason(
  BuildContext context,
  DayPlanChange change,
) {
  final l10n = context.l10n;
  switch (change.type) {
    case DayPlanChangeType.punt:
      final targetDay = change.targetDay;
      final startMin = change.proposedStartMinute;
      if (targetDay != null && startMin != null) {
        final locale = Localizations.localeOf(context).toString();
        final dayLabel = targetDay == change.sourceDay.addDays(1)
            ? l10n.dayPlanTomorrow
            : DateFormat.MMMEd(locale).format(targetDay.toDateTime());
        final timeLabel = TimeBlockVisuals.formatMinute(context, startMin);
        return l10n.dayPlanReasonPunt(dayLabel, timeLabel);
      }
      return change.reason;
    case DayPlanChangeType.skip:
      return l10n.dayPlanReasonSkip;
    case DayPlanChangeType.borrowFun:
      final startMin = change.proposedStartMinute;
      final endMin = change.proposedEndMinute;
      if (startMin != null && endMin != null && change.borrowedMinutes > 0) {
        return l10n.dayPlanReasonBorrowFun(
          change.borrowedMinutes,
          change.borrowedBlockLabel ?? l10n.blockCategoryFun,
          TimeBlockVisuals.formatMinute(context, startMin),
          TimeBlockVisuals.formatMinute(context, endMin),
        );
      }
      return change.reason;
    case DayPlanChangeType.overbookedConflict:
      return l10n.dayPlanReasonConflict;
    case DayPlanChangeType.shift:
      final prevMin = change.previousStartMinute;
      final nextMin = change.proposedStartMinute;
      if (prevMin != null && nextMin != null) {
        return l10n.dayPlanReasonShift(
          TimeBlockVisuals.formatMinute(context, prevMin),
          TimeBlockVisuals.formatMinute(context, nextMin),
        );
      }
      return change.reason;
  }
}

/// Confirm-first bottom sheet displaying proposed schedule adjustments
/// (soft-Fun borrows, punts to future days, routine skips, and unsolvable
/// overbooked conflicts) so nothing mutates until the user explicitly confirms.
class DayPlanProposalSheet extends ConsumerStatefulWidget {
  final DayPlanProposal proposal;

  const DayPlanProposalSheet({super.key, required this.proposal});

  static Future<void> show(
    BuildContext context, {
    required DayPlanProposal proposal,
  }) {
    final theme = Theme.of(context);
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => DayPlanProposalSheet(proposal: proposal),
    );
  }

  @override
  ConsumerState<DayPlanProposalSheet> createState() =>
      _DayPlanProposalSheetState();
}

class _DayPlanProposalSheetState extends ConsumerState<DayPlanProposalSheet> {
  late Set<String> _selectedIds;
  bool _isApplying = false;

  List<DayPlanChange> get _actionableChanges => widget.proposal.majorChanges
      .where((c) => c.type != DayPlanChangeType.overbookedConflict)
      .toList(growable: false);

  @override
  void initState() {
    super.initState();
    _selectedIds = {for (final c in _actionableChanges) c.id};
  }

  String _localizedReason(BuildContext context, DayPlanChange change) =>
      localizedDayPlanChangeReason(context, change);

  void _dismiss() {
    ref
        .read(dismissedDayPlanSignaturesProvider.notifier)
        .dismiss(widget.proposal.day, widget.proposal.majorSignature);
    Navigator.of(context).pop();
  }

  Future<void> _applySelected() async {
    final repo = ref.read(taskRepositoryProvider);
    if (repo == null) return;
    final userId = ref.read(authStateProvider).value?.uid;
    final schedules = ref.read(taskSchedulesProvider).value ?? const [];
    final schedulesById = <String, TaskSchedule>{
      for (final s in schedules) s.id: s,
    };
    NotificationService? notificationService;
    try {
      notificationService = ref.read(notificationServiceProvider);
    } catch (_) {}

    final toApply = _actionableChanges
        .where((c) => _selectedIds.contains(c.id))
        .toList();
    if (toApply.isEmpty) {
      _dismiss();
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
    final proposal = widget.proposal;
    final selectedCount = _actionableChanges
        .where((c) => _selectedIds.contains(c.id))
        .length;

    return DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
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
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.auto_awesome,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          l10n.dayPlanProposalTitle,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.dayPlanProposalSubtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView(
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
                  if (proposal.conflicts.isNotEmpty) ...[
                    _buildSectionHeader(
                      theme,
                      icon: Icons.warning_amber_rounded,
                      color: theme.colorScheme.error,
                      title: l10n.dayPlanSectionConflicts,
                    ),
                    for (final change in proposal.conflicts)
                      _buildConflictCard(context, theme, change),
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
                      key: const Key('day_plan_dismiss_button'),
                      onPressed: _isApplying ? null : _dismiss,
                      child: Text(l10n.dayPlanDismissButton),
                    ),
                  ),
                  if (_actionableChanges.isNotEmpty) ...[
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        key: const Key('day_plan_apply_button'),
                        onPressed: (_isApplying || selectedCount == 0)
                            ? null
                            : _applySelected,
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
    final checked = _selectedIds.contains(change.id);
    return Card(
      key: Key('proposal_change_${change.id}'),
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
              _selectedIds.add(change.id);
            } else {
              _selectedIds.remove(change.id);
            }
          });
        },
        title: Text(
          change.instance.title,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(_localizedReason(context, change)),
        controlAffinity: ListTileControlAffinity.leading,
      ),
    );
  }

  Widget _buildConflictCard(
    BuildContext context,
    ThemeData theme,
    DayPlanChange change,
  ) {
    final currentUserId = ref.watch(authStateProvider).value?.uid;
    final familyId = ref.watch(familyProfileStreamProvider).value?.familyId;
    final Family? family = (familyId != null && familyId.isNotEmpty)
        ? ref.watch(familyStreamProvider(familyId)).value
        : null;
    final hasPartner =
        family != null &&
        currentUserId != null &&
        family.members.values.any((m) => m.userId != currentUserId);

    return Card(
      key: Key('proposal_conflict_${change.instance.id}'),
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
            subtitle: Text(_localizedReason(context, change)),
          ),
          if (hasPartner)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  key: Key('proposal_ask_partner_${change.instance.id}'),
                  icon: const Icon(Icons.handshake_outlined, size: 18),
                  label: Text(context.l10n.askPartnerButton),
                  onPressed: () {
                    final schedules =
                        ref.read(taskSchedulesProvider).value ?? const [];
                    TaskSchedule? schedule;
                    for (final s in schedules) {
                      if (s.id == change.instance.scheduleId) {
                        schedule = s;
                        break;
                      }
                    }
                    AskPartnerHelpSheet.show(
                      context,
                      familyId: family.id,
                      familyMembers: family.members.values.toList(),
                      currentUserId: currentUserId,
                      instance: change.instance,
                      schedule: schedule,
                      initialReason: PartnerHelpReason.overbooked,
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
