import 'dart:convert';

import '../interop/firebase_admin.dart';
import '../interop/firebase_functions.dart';
import '../interop/node_interop.dart';
import '../services/oauth_service.dart';
import 'auth_helpers.dart';

final RegExp _loopbackHostRe = RegExp(
  r'^(localhost|127\.0\.0\.1|\[::1\])(?::(\d{1,5}))?$',
  caseSensitive: false,
);
final RegExp _safeSessionIdRe = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

bool _isValidLoopbackHost(String host) {
  final match = _loopbackHostRe.firstMatch(host);
  if (match == null) return false;
  final portStr = match.group(2);
  if (portStr == null) return true;
  final port = int.tryParse(portStr);
  return port != null && port >= 1 && port <= 65535;
}

/// Resolves the canonical public origin (`https://...`) for OAuth discovery
/// metadata, consent redirects, and `WWW-Authenticate` headers using a strict
/// host allowlist to prevent `X-Forwarded-Host` / `Host` spoofing and cache
/// poisoning.
String resolvePublicOrigin(
  HttpRequest req, {
  String? originOverride,
  String? projectIdOverride,
  String? allowedOriginsEnvOverride,
  bool? allowLoopbackOverride,
}) {
  if (originOverride != null && originOverride.trim().isNotEmpty) {
    final clean = originOverride.trim();
    return clean.endsWith('/') ? clean.substring(0, clean.length - 1) : clean;
  }

  final envOrigin = getEnv('OAUTH_ISSUER_ORIGIN')?.trim();
  if (envOrigin != null && envOrigin.isNotEmpty) {
    return envOrigin.endsWith('/')
        ? envOrigin.substring(0, envOrigin.length - 1)
        : envOrigin;
  }

  final projectId = projectIdOverride ??
      getEnv('GCLOUD_PROJECT') ??
      getEnv('GCP_PROJECT') ??
      'nothing-ever-happens-prod';
  final canonicalOrigin = 'https://$projectId.web.app';

  final allowedHosts = <String>{
    '$projectId.web.app'.toLowerCase(),
    '$projectId.firebaseapp.com'.toLowerCase(),
  };

  final allowedOriginsRaw =
      allowedOriginsEnvOverride ?? getEnv('OAUTH_ALLOWED_ORIGINS');
  if (allowedOriginsRaw != null && allowedOriginsRaw.trim().isNotEmpty) {
    for (final entry in allowedOriginsRaw.split(',')) {
      final trimmed = entry.trim();
      if (trimmed.isEmpty) continue;
      final parsed = Uri.tryParse(
        trimmed.contains('://') ? trimmed : 'https://$trimmed',
      );
      if (parsed != null && parsed.host.isNotEmpty) {
        final hostWithPort = parsed.hasPort && parsed.port != 443
            ? '${parsed.host.toLowerCase()}:${parsed.port}'
            : parsed.host.toLowerCase();
        allowedHosts.add(hostWithPort);
      }
    }
  }

  final allowLoopback =
      allowLoopbackOverride ?? (getEnv('FUNCTIONS_EMULATOR') == 'true');

  final forwardedHost =
      extractHeader(req.headers, ['x-forwarded-host', 'host'])?.trim();
  if (forwardedHost != null && forwardedHost.isNotEmpty) {
    final firstHost = forwardedHost.split(',').first.trim().toLowerCase();
    if (allowedHosts.contains(firstHost)) {
      return 'https://$firstHost';
    }
    if (allowLoopback && _isValidLoopbackHost(firstHost)) {
      final rawProto =
          extractHeader(req.headers, ['x-forwarded-proto'])?.trim();
      final firstProto = rawProto != null && rawProto.isNotEmpty
          ? rawProto.split(',').first.trim().toLowerCase()
          : 'http';
      final proto =
          (firstProto == 'http' || firstProto == 'https') ? firstProto : 'http';
      return '$proto://$firstHost';
    }
  }

  return canonicalOrigin;
}

/// Parses either a JSON object body or `application/x-www-form-urlencoded`
/// string body into a flat `Map<String, dynamic>`.
Map<String, dynamic> parseOAuthBody(dynamic rawBody) {
  if (rawBody is Map) {
    return Map<String, dynamic>.from(rawBody);
  }
  if (rawBody is String && rawBody.trim().isNotEmpty) {
    final trimmed = rawBody.trim();
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    try {
      return Map<String, dynamic>.from(Uri.splitQueryString(trimmed));
    } catch (_) {}
  }
  return <String, dynamic>{};
}

/// Extracts optional HTTP Basic Auth (`client_id:client_secret`) credentials
/// from the `Authorization` header per RFC 6749 §2.3.1.
({String? clientId, String? clientSecret}) extractBasicClientCredentials(
  Map<String, dynamic> headers,
) {
  final authHeader = extractHeader(headers, ['authorization']);
  if (authHeader == null || !authHeader.startsWith('Basic ')) {
    return (clientId: null, clientSecret: null);
  }
  final encoded = authHeader.substring(6).trim();
  if (encoded.isEmpty) return (clientId: null, clientSecret: null);
  try {
    final decoded = utf8.decode(base64.decode(encoded));
    final idx = decoded.indexOf(':');
    if (idx <= 0) return (clientId: null, clientSecret: null);
    final rawId = Uri.decodeQueryComponent(decoded.substring(0, idx));
    final rawSecret = Uri.decodeQueryComponent(decoded.substring(idx + 1));
    return (
      clientId: rawId.isNotEmpty ? rawId : null,
      clientSecret: rawSecret.isNotEmpty ? rawSecret : null,
    );
  } catch (_) {
    return (clientId: null, clientSecret: null);
  }
}

void _writeOAuthResult(HttpResponse res, OAuthServiceResult result) {
  for (final entry in result.headers.entries) {
    res.setHeader(entry.key, entry.value);
  }
  if (result.redirectUrl != null) {
    res.redirect(result.statusCode, result.redirectUrl!);
    return;
  }
  res.status(result.statusCode).json(result.jsonBody ?? const {});
}

/// Unified HTTP router for all OAuth 2.1, discovery metadata, and connected-app
/// session management endpoints fronted by Firebase Hosting rewrites:
///
/// - `GET /.well-known/oauth-protected-resource` (and `/mcp` subpath)
/// - `GET /.well-known/oauth-authorization-server` (and `/mcp` RFC 8414 subpath)
/// - `POST /oauth/register` (RFC 7591 DCR)
/// - `GET /oauth/authorize` (persists request -> 302 `/oauth/consent?request_id=...`)
/// - `GET /oauth/authorize/request` (returns server-verified consent details)
/// - `POST /oauth/approve` (Firebase Auth Bearer -> consumes request_id, mints PKCE code)
/// - `POST /oauth/token` (`authorization_code` + persistent `refresh_token`)
/// - `POST /oauth/revoke` (RFC 7009)
/// - `POST /oauth/pat` (Firebase Auth Bearer -> mints scoped PAT)
/// - `DELETE / POST /oauth/sessions/<tokenId>` (Firebase Auth Bearer -> revokes session)
Future<void> handleOAuthServer(
  HttpRequest req,
  HttpResponse res, {
  FirestoreDatabase? db,
  AuthService? auth,
  OAuthService? service,
  String? originOverride,
  DateTime? now,
}) async {
  final rawPath =
      req.path.isNotEmpty ? req.path : req.originalUrl.split('?').first;
  final path = rawPath.endsWith('/') && rawPath.length > 1
      ? rawPath.substring(0, rawPath.length - 1)
      : rawPath;
  final origin = resolvePublicOrigin(req, originOverride: originOverride);

  try {
    final firestoreDb = db ?? getFirebaseAdminDb();
    final oauth = service ?? OAuthService(firestoreDb);

    // 1. Discovery metadata endpoints (GET)
    if (path == '/.well-known/oauth-protected-resource' ||
        path == '/.well-known/oauth-protected-resource/mcp') {
      if (req.method != 'GET') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      res
          .setHeader('Cache-Control', 'public, max-age=300')
          .status(200)
          .json(oauth.protectedResourceMetadata(origin));
      return;
    }

    if (path == '/.well-known/oauth-authorization-server' ||
        path == '/.well-known/oauth-authorization-server/mcp') {
      if (req.method != 'GET') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      res
          .setHeader('Cache-Control', 'public, max-age=300')
          .status(200)
          .json(oauth.authorizationServerMetadata(origin));
      return;
    }

    // 2. Dynamic Client Registration (POST /oauth/register)
    if (path == '/oauth/register') {
      if (req.method != 'POST') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final body = parseOAuthBody(req.body);
      final result = await oauth.registerClient(body, now: now);
      _writeOAuthResult(res, result);
      return;
    }

    // 3a. Authorization Request Lookup (GET /oauth/authorize/request?request_id=...)
    if (path == '/oauth/authorize/request') {
      if (req.method != 'GET') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final rawReqId = req.query['request_id'];
      if (rawReqId is! String || rawReqId.trim().isEmpty) {
        res
            .setHeader('Cache-Control', 'no-store')
            .setHeader('Pragma', 'no-cache')
            .status(400)
            .json({
          'error': 'invalid_request',
          'error_description': 'request_id query parameter is required.',
        });
        return;
      }
      final result = await oauth.getAuthorizationRequest(
        requestId: rawReqId,
        now: now,
      );
      _writeOAuthResult(res, result);
      return;
    }

    // 3b. Authorization Entry (GET /oauth/authorize -> 302 to /oauth/consent?request_id=...)
    if (path == '/oauth/authorize') {
      if (req.method != 'GET') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final result = await oauth.buildConsentRedirect(
        origin: origin,
        query: req.query,
        now: now,
      );
      _writeOAuthResult(res, result);
      return;
    }

    // 4. Consent Approval (POST /oauth/approve, requires Firebase Auth Bearer token)
    if (path == '/oauth/approve') {
      if (req.method != 'POST') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final verification = await verifyBearerIdToken(req.headers, auth: auth);
      final decoded = verification.decodedToken;
      if (!verification.hasToken || decoded == null || decoded.uid.isEmpty) {
        res.status(401).json({
          'error': 'unauthorized',
          'error_description': 'Valid Firebase Auth Bearer token required.',
        });
        return;
      }
      final body = parseOAuthBody(req.body);
      final result = await oauth.approveAuthorization(
        callerUid: decoded.uid,
        origin: origin,
        body: body,
        now: now,
      );
      _writeOAuthResult(res, result);
      return;
    }

    // 5. Token Exchange & Persistent Refresh (POST /oauth/token)
    if (path == '/oauth/token') {
      if (req.method != 'POST') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final body = parseOAuthBody(req.body);
      final basic = extractBasicClientCredentials(req.headers);
      final result = await oauth.exchangeToken(
        body: body,
        origin: origin,
        basicClientId: basic.clientId,
        basicClientSecret: basic.clientSecret,
        now: now,
      );
      _writeOAuthResult(res, result);
      return;
    }

    // 6. Token Revocation (POST /oauth/revoke, RFC 7009)
    if (path == '/oauth/revoke') {
      if (req.method != 'POST') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final body = parseOAuthBody(req.body);
      final basic = extractBasicClientCredentials(req.headers);
      final result = await oauth.revokeToken(
        body: body,
        basicClientId: basic.clientId,
        basicClientSecret: basic.clientSecret,
        now: now,
      );
      _writeOAuthResult(res, result);
      return;
    }

    // 7. Personal Access Token Creation (POST /oauth/pat, requires Firebase Auth Bearer)
    if (path == '/oauth/pat') {
      if (req.method != 'POST') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final verification = await verifyBearerIdToken(req.headers, auth: auth);
      final decoded = verification.decodedToken;
      if (!verification.hasToken || decoded == null || decoded.uid.isEmpty) {
        res.status(401).json({
          'error': 'unauthorized',
          'error_description': 'Valid Firebase Auth Bearer token required.',
        });
        return;
      }
      final body = parseOAuthBody(req.body);
      final result = await oauth.createPersonalAccessToken(
        callerUid: decoded.uid,
        body: body,
        now: now,
      );
      _writeOAuthResult(res, result);
      return;
    }

    // 8. In-App Session Revocation (DELETE / POST /oauth/sessions/<tokenId>)
    if (path.startsWith('/oauth/sessions/')) {
      if (req.method != 'DELETE' && req.method != 'POST') {
        res.status(405).json({'error': 'method_not_allowed'});
        return;
      }
      final verification = await verifyBearerIdToken(req.headers, auth: auth);
      final decoded = verification.decodedToken;
      if (!verification.hasToken || decoded == null || decoded.uid.isEmpty) {
        res.status(401).json({
          'error': 'unauthorized',
          'error_description': 'Valid Firebase Auth Bearer token required.',
        });
        return;
      }
      final rawSegment = path.substring('/oauth/sessions/'.length).trim();
      String tokenId;
      try {
        tokenId = Uri.decodeComponent(rawSegment).trim();
      } catch (_) {
        res.status(400).json({
          'error': 'invalid_request',
          'error_description': 'Malformed session identifier.',
        });
        return;
      }
      if (!_safeSessionIdRe.hasMatch(tokenId)) {
        res.status(400).json({
          'error': 'invalid_request',
          'error_description': 'Invalid session identifier.',
        });
        return;
      }
      final result = await oauth.revokeUserSession(
        callerUid: decoded.uid,
        tokenId: tokenId,
      );
      _writeOAuthResult(res, result);
      return;
    }

    res.status(404).json({
      'error': 'not_found',
      'error_description': 'Unknown OAuth endpoint.',
    });
  } catch (error) {
    logError('Error executing oauthServer ($path):', error);
    res.status(500).json({
      'error': 'server_error',
      'error_description': 'An internal server error occurred.',
    });
  }
}
