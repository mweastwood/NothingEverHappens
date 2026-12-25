import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/l10n_extension.dart';
import '../logic/partner_help_client.dart';
import '../logic/partner_help_repository.dart';
import 'app_snackbar.dart';

/// Live banner displaying incoming pending partner-help requests with 1-tap
/// "Accept" and "Can't today" actions.
///
/// Renders [SizedBox.shrink] whenever there are no pending requests addressed
/// to the current user (preserving zero layout footprint when idle).
class IncomingHelpRequestsBanner extends ConsumerStatefulWidget {
  final EdgeInsetsGeometry margin;

  const IncomingHelpRequestsBanner({super.key, this.margin = EdgeInsets.zero});

  @override
  ConsumerState<IncomingHelpRequestsBanner> createState() =>
      _IncomingHelpRequestsBannerState();
}

class _IncomingHelpRequestsBannerState
    extends ConsumerState<IncomingHelpRequestsBanner> {
  final Set<String> _respondingIds = {};

  Future<void> _respond(PartnerHelpRequest request, String action) async {
    if (_respondingIds.contains(request.id)) return;
    setState(() => _respondingIds.add(request.id));
    try {
      final client = ref.read(partnerHelpClientProvider);
      final response = await client.respondPartnerHelp(
        familyId: request.familyId,
        requestId: request.id,
        action: action,
      );
      if (!mounted) return;
      if (response.success) {
        final l10n = context.l10n;
        AppSnackBar.show(
          context,
          content: Text(
            action == 'accept'
                ? l10n.incomingHelpAcceptedSnackbar(request.taskTitle)
                : l10n.incomingHelpDeclinedSnackbar(request.taskTitle),
          ),
        );
      } else {
        AppSnackBar.show(
          context,
          content: Text(
            '${context.l10n.errorOccurred}: ${response.error ?? response.statusCode}',
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        AppSnackBar.show(
          context,
          content: Text('${context.l10n.errorOccurred}: $e'),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _respondingIds.remove(request.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final requestsAsync = ref.watch(incomingHelpRequestsProvider);
    final requests = requestsAsync.value ?? const <PartnerHelpRequest>[];
    if (requests.isEmpty) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context).toString();

    return Padding(
      padding: widget.margin,
      child: Column(
        key: const Key('incoming_help_requests_banner'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < requests.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _buildRequestCard(context, theme, locale, requests[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildRequestCard(
    BuildContext context,
    ThemeData theme,
    String locale,
    PartnerHelpRequest request,
  ) {
    final isBusy = _respondingIds.contains(request.id);
    final requesterName = request.requestedByName.trim().isNotEmpty
        ? request.requestedByName.trim()
        : context.l10n.familyTab;
    final dateLabel = DateFormat.MMMEd(
      locale,
    ).format(request.scheduledDate.toDateTime());

    return Card(
      key: Key('incoming_help_card_${request.id}'),
      margin: EdgeInsets.zero,
      color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: theme.colorScheme.secondary.withValues(alpha: 0.35),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.handshake_outlined,
                  size: 18,
                  color: theme.colorScheme.secondary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.l10n.incomingHelpBannerTitle(requesterName),
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.secondary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                Text(
                  dateLabel,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              request.taskTitle,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            if (request.note != null && request.note!.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                request.note!.trim(),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton(
                  key: Key('incoming_help_decline_${request.id}'),
                  onPressed: isBusy ? null : () => _respond(request, 'decline'),
                  child: Text(context.l10n.incomingHelpDeclineButton),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  key: Key('incoming_help_accept_${request.id}'),
                  onPressed: isBusy ? null : () => _respond(request, 'accept'),
                  icon: isBusy
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check, size: 16),
                  label: Text(context.l10n.incomingHelpAcceptButton),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
