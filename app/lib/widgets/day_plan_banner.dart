import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/civil_day.dart';
import '../logic/day_plan_provider.dart';
import '../logic/day_plan_solver.dart';
import '../logic/l10n_extension.dart';
import 'day_plan_proposal_sheet.dart';

/// Compact confirm-first banner surfaced on Dashboard and CalendarDayPane
/// whenever [DayPlanSolver] proposes major changes (punts, skips, soft-Fun
/// borrows, or overbooked conflicts) that have not been dismissed.
class DayPlanBanner extends ConsumerWidget {
  final CivilDay day;
  final EdgeInsetsGeometry margin;

  const DayPlanBanner({
    super.key,
    required this.day,
    this.margin = EdgeInsets.zero,
  });

  String _buildSummary(BuildContext context, DayPlanProposal proposal) {
    final l10n = context.l10n;
    final parts = <String>[];
    if (proposal.punts.isNotEmpty) {
      parts.add(l10n.dayPlanBannerMoveCount(proposal.punts.length));
    }
    if (proposal.skips.isNotEmpty) {
      parts.add(l10n.dayPlanBannerSkipCount(proposal.skips.length));
    }
    if (proposal.funBorrows.isNotEmpty) {
      final mins = proposal.funBorrows.fold<int>(
        0,
        (sum, c) => sum + c.borrowedMinutes,
      );
      parts.add(l10n.dayPlanBannerFunBorrow(mins));
    }
    if (proposal.conflicts.isNotEmpty) {
      parts.add(l10n.dayPlanBannerOverbookedCount(proposal.conflicts.length));
    }
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final plan = ref.watch(dayPlanForDateProvider(day));
    final proposal = plan.proposal;
    if (!proposal.hasMajorChanges) return const SizedBox.shrink();

    final dismissed = ref.watch(dismissedDayPlanSignaturesProvider);
    if (dismissed[day] == proposal.majorSignature) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final l10n = context.l10n;
    final hasWarning =
        proposal.conflicts.isNotEmpty || proposal.funBorrows.isNotEmpty;
    final bgColor = hasWarning
        ? theme.colorScheme.tertiaryContainer.withValues(alpha: 0.65)
        : theme.colorScheme.primaryContainer.withValues(alpha: 0.55);
    final fgColor = hasWarning
        ? theme.colorScheme.onTertiaryContainer
        : theme.colorScheme.onPrimaryContainer;

    return Padding(
      padding: margin,
      child: Material(
        key: const Key('day_plan_review_banner'),
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Icon(
                hasWarning ? Icons.warning_amber_rounded : Icons.auto_awesome,
                color: fgColor,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.dayPlanBannerTitle,
                      style: theme.textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: fgColor,
                      ),
                    ),
                    Text(
                      _buildSummary(context, proposal),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: fgColor.withValues(alpha: 0.9),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                key: const Key('day_plan_review_button'),
                onPressed: () =>
                    DayPlanProposalSheet.show(context, proposal: proposal),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                ),
                child: Text(l10n.dayPlanBannerReviewButton),
              ),
              IconButton(
                key: const Key('day_plan_banner_dismiss_button'),
                icon: Icon(Icons.close, size: 18, color: fgColor),
                visualDensity: VisualDensity.compact,
                tooltip: l10n.dayPlanBannerDismissTooltip,
                onPressed: () {
                  ref
                      .read(dismissedDayPlanSignaturesProvider.notifier)
                      .dismiss(day, proposal.majorSignature);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
