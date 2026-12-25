import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../logic/auth_repository.dart';
import '../logic/connected_apps_client.dart';

/// Lightweight OAuth 2.1 consent screen mounted at `/oauth/consent?request_id=...`
/// for linking Google Gemini Connected Apps, Gemini CLI, and Antigravity to the
/// user's Nothing Ever Happens account via existing Firebase Google Sign-In.
///
/// Security: Never trusts unsigned `client_name`, `redirect_uri`, or `scope`
/// query parameters; fetches authoritative consent metadata from the server
/// using the opaque `request_id` minted by `GET /oauth/authorize`.
class OAuthConsentScreen extends ConsumerStatefulWidget {
  final Uri consentUri;
  final Future<bool> Function(String url)? onRedirect;

  const OAuthConsentScreen({
    super.key,
    required this.consentUri,
    this.onRedirect,
  });

  @override
  ConsumerState<OAuthConsentScreen> createState() => _OAuthConsentScreenState();
}

class _OAuthConsentScreenState extends ConsumerState<OAuthConsentScreen> {
  bool _isLoadingRequest = true;
  OAuthAuthorizationRequestDetails? _requestDetails;
  String? _requestLoadError;

  bool _isSigningIn = false;
  bool _isSubmitting = false;
  String? _errorMessage;
  String? _completedRedirectUrl;

  String get _requestId =>
      widget.consentUri.queryParameters['request_id']?.trim() ?? '';

  @override
  void initState() {
    super.initState();
    _loadAuthorizationRequest();
  }

  Future<void> _loadAuthorizationRequest() async {
    if (_requestId.isEmpty) {
      setState(() {
        _isLoadingRequest = false;
        _requestLoadError =
            'Missing OAuth authorization request_id. Please restart linking from your AI assistant.';
      });
      return;
    }

    setState(() {
      _isLoadingRequest = true;
      _requestLoadError = null;
    });

    final client = ref.read(connectedAppsClientProvider);
    final result = await client.fetchAuthorizationRequest(_requestId);
    if (!mounted) return;
    if (result.success && result.details != null) {
      setState(() {
        _isLoadingRequest = false;
        _requestDetails = result.details;
      });
    } else {
      setState(() {
        _isLoadingRequest = false;
        _requestLoadError =
            result.error ?? 'Authorization request is invalid or expired.';
      });
    }
  }

  Future<void> _signInWithGoogle() async {
    setState(() {
      _isSigningIn = true;
      _errorMessage = null;
    });
    try {
      await ref.read(authRepositoryProvider).signInWithGoogle();
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = 'Sign-in failed: $e';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSigningIn = false;
        });
      }
    }
  }

  Future<bool> _attemptRedirect(String url) async {
    final redirectFn =
        widget.onRedirect ??
        (String target) =>
            launchUrl(Uri.parse(target), webOnlyWindowName: '_self');
    try {
      return await redirectFn(url);
    } catch (_) {
      return false;
    }
  }

  Future<void> _submitDecision({required bool approved}) async {
    final details = _requestDetails;
    if (details == null) return;

    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
    });
    try {
      final client = ref.read(connectedAppsClientProvider);
      final result = await client.approveAuthorization(
        requestId: details.requestId,
        approved: approved,
      );
      if (!result.success || result.redirectUrl == null) {
        if (mounted) {
          setState(() {
            _errorMessage =
                result.error ?? 'Could not complete authorization request.';
          });
        }
        return;
      }

      final url = result.redirectUrl!;
      final launched = await _attemptRedirect(url);
      if (mounted && !launched) {
        setState(() {
          _completedRedirectUrl = url;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  static String _scopeDescription(String scope) {
    switch (scope) {
      case 'mcp:read':
        return 'Read your day plan, protected time blocks, tasks, and partner availability';
      case 'mcp:write':
        return 'Create tasks, mark tasks done, and apply confirmed replan proposals';
      case 'mcp:partner_help':
        return 'Send and respond to family partner help requests';
      default:
        return scope;
    }
  }

  static IconData _scopeIcon(String scope) {
    switch (scope) {
      case 'mcp:read':
        return Icons.visibility_outlined;
      case 'mcp:write':
        return Icons.edit_calendar_outlined;
      case 'mcp:partner_help':
        return Icons.handshake_outlined;
      default:
        return Icons.verified_user_outlined;
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authStateProvider);
    final theme = Theme.of(context);

    Widget content;
    if (_isLoadingRequest) {
      content = _buildLoading(theme, 'Verifying authorization request...');
    } else if (_requestLoadError != null || _requestDetails == null) {
      content = _buildInvalidRequest(
        theme,
        _requestLoadError ??
            'Authorization request is missing or expired. Please try linking again.',
      );
    } else if (_completedRedirectUrl != null) {
      content = _buildManualRedirectFallback(theme, _requestDetails!);
    } else if (authState.isLoading) {
      content = _buildLoading(theme, 'Checking your account...');
    } else if (authState.value == null) {
      content = _buildSignInPrompt(theme, _requestDetails!);
    } else {
      final user = authState.value!;
      content = _buildConsentCard(
        theme,
        _requestDetails!,
        user.email ?? user.uid,
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Connect to Nothing Ever Happens')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Card(
              child: Padding(padding: const EdgeInsets.all(24), child: content),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoading(ThemeData theme, String label) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(key: Key('oauth_consent_loading')),
        const SizedBox(height: 16),
        Text(
          label,
          style: theme.textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildInvalidRequest(ThemeData theme, String message) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(Icons.error_outline, size: 48, color: theme.colorScheme.error),
        const SizedBox(height: 16),
        Text(
          'Invalid Authorization Request',
          style: theme.textTheme.titleLarge,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          message,
          style: theme.textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _buildSignInPrompt(
    ThemeData theme,
    OAuthAuthorizationRequestDetails details,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(Icons.auto_awesome, size: 44, color: theme.colorScheme.primary),
        const SizedBox(height: 16),
        Text(
          'Sign in to connect ${details.clientName}',
          style: theme.textTheme.titleLarge,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          'Sign in with your Google account to review permissions for ${details.clientName} (${details.redirectHost}).',
          style: theme.textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: 12),
          Text(
            _errorMessage!,
            style: TextStyle(color: theme.colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 24),
        FilledButton.icon(
          key: const Key('oauth_consent_sign_in_button'),
          onPressed: _isSigningIn ? null : _signInWithGoogle,
          icon: _isSigningIn
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.login),
          label: Text(_isSigningIn ? 'Signing in...' : 'Sign in with Google'),
        ),
      ],
    );
  }

  Widget _buildConsentCard(
    ThemeData theme,
    OAuthAuthorizationRequestDetails details,
    String accountLabel,
  ) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(Icons.link, size: 40, color: theme.colorScheme.primary),
        const SizedBox(height: 12),
        Text(
          'Authorize ${details.clientName}?',
          style: theme.textTheme.titleLarge,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 6),
        Text(
          'Signed in as $accountLabel',
          style: theme.textTheme.bodySmall,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 4),
        Text(
          'Redirect host: ${details.redirectHost}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        const Divider(height: 28),
        Text('Requested permissions:', style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        for (final scope in details.scopes)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _scopeIcon(scope),
                  size: 20,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _scopeDescription(scope),
                        style: theme.textTheme.bodyMedium,
                      ),
                      Text(
                        scope,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            'Confirm-first guardrail: AI assistants must preview major schedule changes before applying them. You can revoke access anytime in Settings → AI & Connected Apps.',
            style: theme.textTheme.bodySmall,
          ),
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: 12),
          Text(
            _errorMessage!,
            style: TextStyle(color: theme.colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                key: const Key('oauth_consent_deny_button'),
                onPressed: _isSubmitting
                    ? null
                    : () => _submitDecision(approved: false),
                child: const Text('Deny'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton(
                key: const Key('oauth_consent_approve_button'),
                onPressed: _isSubmitting
                    ? null
                    : () => _submitDecision(approved: true),
                child: _isSubmitting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Approve'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildManualRedirectFallback(
    ThemeData theme,
    OAuthAuthorizationRequestDetails details,
  ) {
    final url = _completedRedirectUrl!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Icon(
          Icons.check_circle_outline,
          size: 48,
          color: theme.colorScheme.primary,
        ),
        const SizedBox(height: 12),
        Text(
          'Authorization Ready',
          style: theme.textTheme.titleLarge,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        Text(
          'Return to ${details.clientName} to complete linking, or copy the callback URL below:',
          style: theme.textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const Key('oauth_consent_retry_redirect_button'),
          onPressed: () => _attemptRedirect(url),
          icon: const Icon(Icons.open_in_new),
          label: const Text('Retry Redirect'),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('oauth_consent_copy_callback_button'),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: url));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Callback URL copied')),
            );
          },
          icon: const Icon(Icons.copy),
          label: const Text('Copy Callback URL'),
        ),
      ],
    );
  }
}
