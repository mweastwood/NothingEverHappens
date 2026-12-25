import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/app_clock.dart';
import '../logic/civil_day.dart';
import '../logic/day_plan_solver.dart';
import '../logic/family.dart';
import '../logic/l10n_extension.dart';
import '../logic/partner_help_client.dart';
import '../logic/partner_help_repository.dart';
import '../logic/task_instance.dart';
import '../logic/task_schedule.dart';
import '../logic/utils/format_utils.dart';
import 'time_blocks_editor_sheet.dart';

/// Confirm-first bottom sheet for asking a family partner to take over a task
/// instance. Never mutates or moves the task until the partner explicitly
/// accepts the request.
class AskPartnerHelpSheet extends ConsumerStatefulWidget {
  final String familyId;
  final List<FamilyMember> familyMembers;
  final String currentUserId;
  final TaskInstance instance;
  final TaskSchedule? schedule;
  final PartnerHelpReason initialReason;

  const AskPartnerHelpSheet({
    super.key,
    required this.familyId,
    required this.familyMembers,
    required this.currentUserId,
    required this.instance,
    this.schedule,
    this.initialReason = PartnerHelpReason.runningBehind,
  });

  static Future<bool?> show(
    BuildContext context, {
    required String familyId,
    required List<FamilyMember> familyMembers,
    required String currentUserId,
    required TaskInstance instance,
    TaskSchedule? schedule,
    PartnerHelpReason initialReason = PartnerHelpReason.runningBehind,
  }) {
    final container = ProviderScope.containerOf(context);
    final theme = Theme.of(context);
    return showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => UncontrolledProviderScope(
        container: container,
        child: AskPartnerHelpSheet(
          familyId: familyId,
          familyMembers: familyMembers,
          currentUserId: currentUserId,
          instance: instance,
          schedule: schedule,
          initialReason: initialReason,
        ),
      ),
    );
  }

  @override
  ConsumerState<AskPartnerHelpSheet> createState() =>
      _AskPartnerHelpSheetState();
}

class _AskPartnerHelpSheetState extends ConsumerState<AskPartnerHelpSheet> {
  late List<FamilyMember> _partners;
  String? _selectedPartnerId;
  late PartnerHelpReason _reason;
  final TextEditingController _noteController = TextEditingController();
  bool _isSending = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _partners =
        widget.familyMembers
            .where((m) => m.userId != widget.currentUserId)
            .toList()
          ..sort(
            (a, b) => _memberLabel(
              a,
            ).toLowerCase().compareTo(_memberLabel(b).toLowerCase()),
          );
    _selectedPartnerId = _partners.isNotEmpty ? _partners.first.userId : null;
    _reason = widget.initialReason;
  }

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  static String _memberLabel(FamilyMember member) {
    final name = member.displayName.trim();
    if (name.isNotEmpty) return name;
    final email = member.email.trim();
    if (email.isNotEmpty) return email;
    return member.userId;
  }

  String _reasonLabel(BuildContext context, PartnerHelpReason reason) {
    final l10n = context.l10n;
    switch (reason) {
      case PartnerHelpReason.runningBehind:
        return l10n.askPartnerReasonRunningBehind;
      case PartnerHelpReason.overbooked:
        return l10n.askPartnerReasonOverbooked;
      case PartnerHelpReason.lowEnergy:
        return l10n.askPartnerReasonLowEnergy;
      case PartnerHelpReason.custom:
        return l10n.askPartnerReasonCustom;
    }
  }

  String _formatAvailabilityHint(
    BuildContext context,
    PartnerAvailabilitySummary summary,
  ) {
    final l10n = context.l10n;
    final isToday = summary.day == CivilDay.fromDateTime(AppClock.now);
    final durationLabel = FormatUtils.formatDuration(
      Duration(minutes: summary.remainingOpenMinutes),
      compact: true,
    );
    if (!summary.hasTimeBlocks) {
      return isToday
          ? l10n.partnerAvailabilityCapacityHint(durationLabel)
          : l10n.partnerAvailabilityCapacityOnDay(durationLabel);
    }
    if (!summary.hasOpenTime) {
      return isToday
          ? l10n.partnerAvailabilityBusyToday
          : l10n.partnerAvailabilityNoOpenTimeOnDay;
    }
    if (!isToday) {
      return l10n.partnerAvailabilityOpenOnDay(durationLabel);
    }
    final nextStart = summary.nextFreeStartMinute;
    if (summary.isCurrentlyBusy && nextStart != null) {
      final timeLabel = TimeBlockVisuals.formatMinute(context, nextStart);
      final blockLabel = summary.currentBlockLabel?.trim();
      if (blockLabel != null && blockLabel.isNotEmpty) {
        return l10n.partnerAvailabilityInBlockFreeAfter(
          blockLabel,
          durationLabel,
          timeLabel,
        );
      }
      return l10n.partnerAvailabilityFreeAfter(durationLabel, timeLabel);
    }
    return l10n.partnerAvailabilityFreeNow(durationLabel);
  }

  Future<void> _sendRequest() async {
    final targetUserId = _selectedPartnerId;
    if (targetUserId == null || targetUserId.isEmpty || _isSending) return;

    final selectedMember = _partners.firstWhere(
      (m) => m.userId == targetUserId,
      orElse: () => _partners.first,
    );
    final partnerName = _memberLabel(selectedMember);

    setState(() {
      _isSending = true;
      _errorMessage = null;
    });
    try {
      final client = ref.read(partnerHelpClientProvider);
      final durationMinutes = DayPlanSolver.effectiveDurationMinutes(
        widget.instance,
        widget.schedule,
      );
      final response = await client.requestPartnerHelp(
        familyId: widget.familyId,
        instanceId: widget.instance.id,
        scheduleId: widget.instance.scheduleId,
        targetUserId: targetUserId,
        taskTitle: widget.instance.title,
        taskDescription: widget.instance.description.isNotEmpty
            ? widget.instance.description
            : widget.schedule?.description,
        scheduledDate: widget.instance.scheduledDate,
        estimatedDurationMinutes: durationMinutes,
        isFamilyTask: widget.instance.isFamily,
        reason: _reason,
        note: _noteController.text.trim().isEmpty
            ? null
            : _noteController.text.trim(),
      );

      if (!mounted) return;
      if (response.success) {
        final l10n = context.l10n;
        final messenger = ScaffoldMessenger.of(context);
        Navigator.of(context).pop(true);
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              response.alreadyPending
                  ? l10n.askPartnerAlreadyPendingSnackbar(partnerName)
                  : l10n.askPartnerSentSnackbar(partnerName),
            ),
          ),
        );
      } else {
        setState(() {
          _errorMessage =
              '${context.l10n.errorOccurred}: ${response.error ?? response.statusCode}';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = '${context.l10n.errorOccurred}: $e';
        });
      }
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final locale = Localizations.localeOf(context).toString();
    final formattedDate = DateFormat.MMMEd(
      locale,
    ).format(widget.instance.scheduledDate.toDateTime());

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: theme.colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Icon(
                  Icons.handshake_outlined,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.askPartnerForHelpTitle,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(false),
                ),
              ],
            ),
            Text(
              l10n.askPartnerForHelpSubtitle,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),

            // Task summary chip/card
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest.withValues(
                  alpha: 0.55,
                ),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.task_alt,
                    size: 18,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.instance.title,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          formattedDate,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            if (_partners.isEmpty) ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Text(
                  l10n.askPartnerNoMembersAvailable,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ] else ...[
              Text(
                l10n.askPartnerSelectMemberLabel,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              for (final member in _partners)
                _buildPartnerCard(context, member),
              const SizedBox(height: 16),

              Text(
                l10n.askPartnerReasonLabel,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final r in PartnerHelpReason.values)
                    ChoiceChip(
                      key: Key('ask_partner_reason_${r.toJson()}'),
                      label: Text(_reasonLabel(context, r)),
                      selected: _reason == r,
                      onSelected: _isSending
                          ? null
                          : (_) => setState(() => _reason = r),
                    ),
                ],
              ),
              const SizedBox(height: 16),

              TextField(
                key: const Key('ask_partner_note_field'),
                controller: _noteController,
                enabled: !_isSending,
                maxLength: 200,
                maxLines: 2,
                decoration: InputDecoration(
                  labelText: l10n.askPartnerNoteLabel,
                  hintText: l10n.askPartnerNoteHint,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),

              if (_errorMessage != null) ...[
                Container(
                  key: const Key('ask_partner_error_banner'),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 18,
                        color: theme.colorScheme.onErrorContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _errorMessage!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],

              FilledButton.icon(
                key: const Key('ask_partner_send_button'),
                onPressed: (_isSending || _selectedPartnerId == null)
                    ? null
                    : _sendRequest,
                icon: _isSending
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_outlined, size: 18),
                label: Text(l10n.askPartnerSendButton),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPartnerCard(BuildContext context, FamilyMember member) {
    final theme = Theme.of(context);
    final selected = _selectedPartnerId == member.userId;
    final availabilityAsync = ref.watch(
      partnerAvailabilityProvider((
        partnerUserId: member.userId,
        day: widget.instance.scheduledDate,
      )),
    );
    final availabilityHint = availabilityAsync.when(
      data: (summary) =>
          summary != null ? _formatAvailabilityHint(context, summary) : null,
      loading: () => null,
      error: (_, _) => null,
    );

    return Card(
      key: Key('ask_partner_member_${member.userId}'),
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected
              ? theme.colorScheme.primary
              : theme.colorScheme.outlineVariant,
          width: selected ? 1.5 : 1.0,
        ),
      ),
      child: ListTile(
        leading: Icon(
          selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          color: selected
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurfaceVariant,
        ),
        title: Text(
          _memberLabel(member),
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: availabilityHint != null ? Text(availabilityHint) : null,
        onTap: _isSending
            ? null
            : () => setState(() => _selectedPartnerId = member.userId),
      ),
    );
  }
}
