import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/auth_repository.dart';
import '../logic/connected_apps_client.dart';
import '../logic/firestore_paths.dart';
import '../logic/task_repository.dart';

/// Settings → AI & Connected Apps screen allowing users to:
/// 1. Copy the MCP Server URL (`https://<origin>/mcp`) for Gemini Connected Apps,
///    Gemini CLI, or Antigravity.
/// 2. Inspect and revoke linked OAuth 2.1 sessions & scoped Personal Access Tokens.
/// 3. Mint optional scoped Personal Access Tokens (`neh_pat_*`) for CLI / scripts.
class ConnectedAppsScreen extends ConsumerStatefulWidget {
  const ConnectedAppsScreen({super.key});

  @override
  ConsumerState<ConnectedAppsScreen> createState() =>
      _ConnectedAppsScreenState();
}

class _ConnectedAppsScreenState extends ConsumerState<ConnectedAppsScreen> {
  final Set<String> _revokingIds = {};

  Future<void> _revokeSession(ConnectedAppSession session) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Revoke Access?'),
        content: Text(
          'Disconnect "${session.clientName}"? It will immediately lose access to your schedule and tasks.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Revoke'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _revokingIds.add(session.id));
    try {
      final client = ref.read(connectedAppsClientProvider);
      var revoked = await client.revokeSession(session.id);
      if (!revoked) {
        // Fallback: delete directly in Firestore (permitted by firestore.rules self-delete).
        final firestore = ref.read(firestoreProvider);
        final user = ref.read(authStateProvider).value;
        if (firestore != null && user != null) {
          try {
            await firestore
                .collection(FirestorePaths.users)
                .doc(user.uid)
                .collection(FirestorePaths.oauthTokens)
                .doc(session.id)
                .delete();
            revoked = true;
          } catch (_) {
            revoked = false;
          }
        }
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              revoked
                  ? 'Revoked "${session.clientName}"'
                  : 'Failed to revoke "${session.clientName}"',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _revokingIds.remove(session.id));
      }
    }
  }

  Future<void> _showCreatePatDialog() async {
    final created = await showDialog<PersonalAccessTokenResult>(
      context: context,
      builder: (_) =>
          _CreatePatDialog(client: ref.read(connectedAppsClientProvider)),
    );

    if (created != null && created.token != null && mounted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Copy Your Token Now'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'For security, this token will only be shown once. Store it securely in your MCP client config:',
              ),
              const SizedBox(height: 12),
              SelectableText(
                created.token!,
                key: const Key('created_pat_token_value'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ],
          ),
          actions: [
            OutlinedButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: created.token!));
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('Token copied')));
              },
              icon: const Icon(Icons.copy),
              label: const Text('Copy'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      );
    }
  }

  static String _formatDate(DateTime? dt) {
    if (dt == null) return 'Never';
    final local = dt.toLocal();
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    return '${local.year}-$m-$d';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final client = ref.watch(connectedAppsClientProvider);
    final mcpUrl = client.resolveMcpEndpointUrl();
    final sessionsAsync = ref.watch(connectedAppSessionsProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('AI & Connected Apps')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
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
                      Text(
                        'MCP Server Endpoint',
                        style: theme.textTheme.titleMedium,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Connect Google Gemini (Connected Apps), Gemini CLI, or Antigravity via OAuth 2.1 + PKCE using this URL:',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: SelectableText(
                            mcpUrl,
                            key: const Key('mcp_endpoint_url_text'),
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 13,
                            ),
                          ),
                        ),
                        IconButton(
                          key: const Key('copy_mcp_url_button'),
                          tooltip: 'Copy MCP URL',
                          icon: const Icon(Icons.copy),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: mcpUrl));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('MCP endpoint URL copied'),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Linked Apps & Tokens', style: theme.textTheme.titleMedium),
              FilledButton.tonalIcon(
                key: const Key('create_pat_button'),
                onPressed: _showCreatePatDialog,
                icon: const Icon(Icons.key),
                label: const Text('New Token'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          sessionsAsync.when(
            loading: () => const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            ),
            error: (err, _) => Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text('Error loading connected apps: $err'),
              ),
            ),
            data: (sessions) {
              if (sessions.isEmpty) {
                return Card(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      'No connected AI apps or personal tokens yet. Link Nothing Ever Happens in Gemini or create a scoped token above.',
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                );
              }
              final now = DateTime.now();
              return Column(
                children: [
                  for (final session in sessions)
                    Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: Icon(
                          session.isPat ? Icons.vpn_key : Icons.auto_awesome,
                        ),
                        title: Wrap(
                          spacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(session.clientName),
                            if (session.isExpiredAt(now))
                              Chip(
                                key: Key('expired_badge_${session.id}'),
                                label: Text(
                                  'Expired',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: theme.colorScheme.onErrorContainer,
                                  ),
                                ),
                                backgroundColor:
                                    theme.colorScheme.errorContainer,
                                visualDensity: VisualDensity.compact,
                              ),
                          ],
                        ),
                        subtitle: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${session.isPat ? "Personal Token" : "OAuth 2.1"} • Linked ${_formatDate(session.createdAt)} • Last used ${_formatDate(session.lastUsedAt)}',
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                for (final scope in session.scopes)
                                  Chip(
                                    label: Text(
                                      scope,
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                    visualDensity: VisualDensity.compact,
                                  ),
                              ],
                            ),
                          ],
                        ),
                        trailing: _revokingIds.contains(session.id)
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : TextButton(
                                key: Key('revoke_session_${session.id}'),
                                onPressed: () => _revokeSession(session),
                                child: Text(
                                  'Revoke',
                                  style: TextStyle(
                                    color: theme.colorScheme.error,
                                  ),
                                ),
                              ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _CreatePatDialog extends StatefulWidget {
  final ConnectedAppsClient client;

  const _CreatePatDialog({required this.client});

  @override
  State<_CreatePatDialog> createState() => _CreatePatDialogState();
}

class _CreatePatDialogState extends State<_CreatePatDialog> {
  final TextEditingController _nameController = TextEditingController(
    text: 'Gemini CLI',
  );
  final Set<String> _selectedScopes = {
    'mcp:read',
    'mcp:write',
    'mcp:partner_help',
  };
  int _expiresInDays = 90;
  bool _isCreating = false;
  String? _errorMsg;

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      _isCreating = true;
      _errorMsg = null;
    });
    final result = await widget.client.createPersonalAccessToken(
      name: _nameController.text.trim().isEmpty
          ? 'Personal Access Token'
          : _nameController.text.trim(),
      scopes: _selectedScopes.toList(),
      expiresInDays: _expiresInDays,
    );
    if (!mounted) return;
    if (result.success) {
      Navigator.of(context).pop(result);
    } else {
      setState(() {
        _isCreating = false;
        _errorMsg = result.error ?? 'Failed to create token.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Create Personal Access Token'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const Key('pat_name_field'),
              controller: _nameController,
              decoration: const InputDecoration(
                labelText: 'Token Label',
                hintText: 'e.g. Gemini CLI, Home Script',
              ),
            ),
            const SizedBox(height: 16),
            const Text('Scopes', style: TextStyle(fontWeight: FontWeight.bold)),
            for (final scope in ConnectedAppsClient.allScopes)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: _selectedScopes.contains(scope),
                title: Text(scope),
                onChanged: _isCreating
                    ? null
                    : (checked) {
                        setState(() {
                          if (checked == true) {
                            _selectedScopes.add(scope);
                          } else {
                            _selectedScopes.remove(scope);
                          }
                        });
                      },
              ),
            const SizedBox(height: 8),
            DropdownButtonFormField<int>(
              initialValue: _expiresInDays,
              decoration: const InputDecoration(labelText: 'Expiration'),
              items: const [
                DropdownMenuItem(value: 30, child: Text('30 days')),
                DropdownMenuItem(value: 90, child: Text('90 days')),
                DropdownMenuItem(value: 365, child: Text('1 year')),
              ],
              onChanged: _isCreating
                  ? null
                  : (v) {
                      if (v != null) {
                        setState(() => _expiresInDays = v);
                      }
                    },
            ),
            if (_errorMsg != null) ...[
              const SizedBox(height: 8),
              Text(
                _errorMsg!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isCreating ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('create_pat_confirm_button'),
          onPressed: _isCreating || _selectedScopes.isEmpty ? null : _submit,
          child: _isCreating
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Create'),
        ),
      ],
    );
  }
}
