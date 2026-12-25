import '../interop/firebase_admin.dart';
import '../interop/firebase_functions.dart';
import '../interop/node_interop.dart';
import '../services/mcp_service.dart';
import '../services/oauth_service.dart';
import 'auth_helpers.dart';
import 'oauth_handlers.dart';

const String _exposedMcpHeaders =
    'WWW-Authenticate, MCP-Protocol-Version, Mcp-Session-Id';

/// Stateless Streamable HTTP MCP transport handler (`POST /mcp`, `DELETE /mcp`).
///
/// Enforces OAuth 2.1 Bearer tokens (`neh_at_*`), scoped PATs (`neh_pat_*`), or
/// Firebase ID tokens via [OAuthService.verifyMcpBearerToken], returning RFC 9728
/// `WWW-Authenticate` challenges on HTTP 401 and HTTP 403 (`insufficient_scope`).
Future<void> handleMcpServer(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  MessagingService? messaging,
  OAuthService? oauthService,
  McpService? mcpService,
  String? originOverride,
  DateTime? now,
}) async {
  res.setHeader('Access-Control-Expose-Headers', _exposedMcpHeaders);

  final origin = resolvePublicOrigin(req, originOverride: originOverride);
  final resourceMetaUrl = '$origin/.well-known/oauth-protected-resource';

  if (req.method == 'DELETE') {
    // Stateless MCP server: acknowledge client session termination cleanly.
    res.status(204).send('');
    return;
  }

  if (req.method != 'POST') {
    res.setHeader('Allow', 'POST, DELETE, OPTIONS').status(405).json({
      'jsonrpc': '2.0',
      'error': {
        'code': -32000,
        'message':
            'Method Not Allowed. Use POST for Streamable HTTP MCP requests.',
      },
    });
    return;
  }

  final firestoreDb = db ?? getFirebaseAdminDb();
  final oauth = oauthService ?? OAuthService(firestoreDb);

  AuthService? firebaseAuth = auth;
  if (firebaseAuth == null) {
    try {
      firebaseAuth = getFirebaseAdminAuth();
    } catch (_) {}
  }

  final bearerToken = extractBearerToken(req.headers);
  final authContext = await oauth.verifyMcpBearerToken(
    bearerToken: bearerToken,
    firebaseAuth: firebaseAuth,
    now: now,
  );

  if (authContext == null) {
    res
        .setHeader(
          'WWW-Authenticate',
          'Bearer resource_metadata="$resourceMetaUrl", scope="${OAuthService.supportedScopes.join(' ')}"',
        )
        .status(401)
        .json({
      'error': 'unauthorized',
      'error_description':
          'Valid OAuth 2.1 access token, PAT, or Firebase ID token required.',
    });
    return;
  }

  MessagingService? msgService = messaging;
  if (msgService == null && mcpService == null) {
    try {
      msgService = getFirebaseAdminMessaging();
    } catch (_) {}
  }

  final mcp = mcpService ?? McpService(firestoreDb, messaging: msgService);

  final body = req.body;
  if (body is List) {
    if (body.isEmpty) {
      res.status(400).json({
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32600, 'message': 'Empty JSON-RPC batch.'},
      });
      return;
    }
    final responses = <Map<String, dynamic>>[];
    McpScopeDeniedException? firstScopeDenied;
    for (final item in body) {
      if (item is! Map) {
        responses.add({
          'jsonrpc': '2.0',
          'id': null,
          'error': {'code': -32600, 'message': 'Invalid Request in batch.'},
        });
        continue;
      }
      final reqMap = Map<String, dynamic>.from(item);
      try {
        final outcome = await mcp.handleJsonRpc(
          request: reqMap,
          auth: authContext,
          now: now,
        );
        if (outcome.body != null) {
          responses.add(outcome.body!);
        }
      } on McpScopeDeniedException catch (e) {
        firstScopeDenied ??= e;
        if (body.length == 1) {
          res
              .setHeader(
                'WWW-Authenticate',
                'Bearer error="insufficient_scope", scope="${e.requiredScope}", resource_metadata="$resourceMetaUrl"',
              )
              .status(403)
              .json({
            'error': 'insufficient_scope',
            'error_description': e.message,
            'scope': e.requiredScope,
          });
          return;
        }
        // In multi-item batches, preserve prior items' responses and return a
        // per-item JSON-RPC error instead of aborting the batch mid-flight.
        if (reqMap.containsKey('id')) {
          responses.add({
            'jsonrpc': '2.0',
            'id': reqMap['id'],
            'error': {
              'code': -32003,
              'message': e.message,
              'data': {
                'error': 'insufficient_scope',
                'scope': e.requiredScope,
              },
            },
          });
        }
      }
    }
    if (firstScopeDenied != null) {
      res.setHeader(
        'WWW-Authenticate',
        'Bearer error="insufficient_scope", scope="${firstScopeDenied.requiredScope}", resource_metadata="$resourceMetaUrl"',
      );
    }
    if (responses.isEmpty) {
      res.status(202).send('');
      return;
    }
    res.status(200).json(responses);
    return;
  }

  if (body is! Map) {
    res.status(400).json({
      'jsonrpc': '2.0',
      'id': null,
      'error': {
        'code': -32700,
        'message':
            'Parse error: expected a JSON-RPC 2.0 object or batch array.',
      },
    });
    return;
  }

  try {
    final outcome = await mcp.handleJsonRpc(
      request: Map<String, dynamic>.from(body),
      auth: authContext,
      now: now,
    );
    if (outcome.httpStatus == 202 || outcome.body == null) {
      res.status(202).send('');
      return;
    }
    res.status(outcome.httpStatus).json(outcome.body);
  } on McpScopeDeniedException catch (e) {
    res
        .setHeader(
          'WWW-Authenticate',
          'Bearer error="insufficient_scope", scope="${e.requiredScope}", resource_metadata="$resourceMetaUrl"',
        )
        .status(403)
        .json({
      'error': 'insufficient_scope',
      'error_description': e.message,
      'scope': e.requiredScope,
    });
  } catch (error) {
    logError('Unhandled error in mcpServer:', error);
    res.status(500).json({
      'jsonrpc': '2.0',
      'id': body['id'],
      'error': {
        'code': -32603,
        'message': 'Internal server error.',
      },
    });
  }
}
