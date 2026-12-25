import 'dart:convert';
import 'dart:math';

import 'package:core/core.dart';
import 'package:crypto/crypto.dart';

import '../interop/abstract_admin.dart';
import '../interop/node_interop.dart';

/// Resolved authentication and authorization context for an MCP request.
class McpAuthContext {
  final String uid;
  final Set<String> scopes;
  final String authType; // 'oauth' | 'pat' | 'firebase'
  final String? clientId;
  final String? tokenId;

  const McpAuthContext({
    required this.uid,
    required this.scopes,
    required this.authType,
    this.clientId,
    this.tokenId,
  });

  bool hasScope(String scope) => scopes.contains(scope);
}

/// Structured HTTP response returned by [OAuthService] operations.
class OAuthServiceResult {
  final int statusCode;
  final Map<String, dynamic>? jsonBody;
  final String? redirectUrl;
  final Map<String, String> headers;

  const OAuthServiceResult({
    required this.statusCode,
    this.jsonBody,
    this.redirectUrl,
    this.headers = const {},
  });

  bool get isSuccess => statusCode >= 200 && statusCode < 400;
}

/// OAuth 2.1 + PKCE (`S256`) + Dynamic Client Registration (RFC 7591) +
/// Persistent Refresh Token + Revocation (RFC 7009) service designed for
/// Google Gemini Connected Apps Platform, Gemini CLI, and Antigravity.
class OAuthService {
  static const String scopeRead = 'mcp:read';
  static const String scopeWrite = 'mcp:write';
  static const String scopePartnerHelp = 'mcp:partner_help';

  static const List<String> supportedScopes = [
    scopeRead,
    scopeWrite,
    scopePartnerHelp,
  ];

  static const Duration authRequestTtl = Duration(minutes: 10);
  static const Duration authCodeTtl = Duration(minutes: 5);
  static const Duration accessTokenTtl = Duration(hours: 1);
  static const Duration refreshTokenTtl = Duration(days: 90);
  static const Duration lastUsedWriteThrottle = Duration(minutes: 5);

  static const String colClients = 'oauthClients';
  static const String colAuthRequests = 'oauthAuthRequests';
  static const String colCodes = 'oauthCodes';
  static const String colAccessLookup = 'oauthTokenLookup';
  static const String colRefreshLookup = 'oauthRefreshLookup';
  static const String subcolUserTokens = 'oauthTokens';

  static const Map<String, String> _noStoreHeaders = {
    'Cache-Control': 'no-store',
    'Pragma': 'no-cache',
  };

  static final RegExp _googleRedirectHostRe = RegExp(
    r'^oauth-redirect(-sandbox)?\.googleusercontent\.com$',
    caseSensitive: false,
  );
  static final RegExp _pkceVerifierRe = RegExp(r'^[A-Za-z0-9._~-]{43,128}$');
  static final RegExp _pkceChallengeRe = RegExp(r'^[A-Za-z0-9_-]{43,128}$');
  static final RegExp _safeIdRe = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final RegExp _controlCharsRe = RegExp(r'[\x00-\x1F\x7F]');
  static final RegExp _encodedTraversalRe =
      RegExp(r'%2[ef]|%5c', caseSensitive: false);

  final FirestoreDatabase db;
  final Random _random;
  final String? extraAllowedRedirectHostsEnv;

  OAuthService(
    this.db, {
    Random? random,
    this.extraAllowedRedirectHostsEnv,
  }) : _random = random ?? Random.secure();

  /// Computes RFC 9728 Protected Resource Metadata (`/.well-known/oauth-protected-resource`).
  Map<String, dynamic> protectedResourceMetadata(String origin) {
    final cleanOrigin = _normalizeOrigin(origin);
    return {
      'resource': '$cleanOrigin/mcp',
      'authorization_servers': [cleanOrigin],
      'scopes_supported': supportedScopes,
      'bearer_methods_supported': ['header'],
    };
  }

  /// Computes RFC 8414 Authorization Server Metadata (`/.well-known/oauth-authorization-server`).
  Map<String, dynamic> authorizationServerMetadata(String origin) {
    final cleanOrigin = _normalizeOrigin(origin);
    return {
      'issuer': cleanOrigin,
      'authorization_endpoint': '$cleanOrigin/oauth/authorize',
      'token_endpoint': '$cleanOrigin/oauth/token',
      'registration_endpoint': '$cleanOrigin/oauth/register',
      'revocation_endpoint': '$cleanOrigin/oauth/revoke',
      'response_types_supported': ['code'],
      'grant_types_supported': ['authorization_code', 'refresh_token'],
      'token_endpoint_auth_methods_supported': [
        'none',
        'client_secret_post',
        'client_secret_basic',
      ],
      'code_challenge_methods_supported': ['S256'],
      'scopes_supported': supportedScopes,
      'revocation_endpoint_auth_methods_supported': [
        'none',
        'client_secret_post',
        'client_secret_basic',
      ],
    };
  }

  /// RFC 7591 Dynamic Client Registration (`POST /oauth/register`).
  Future<OAuthServiceResult> registerClient(
    Map<String, dynamic> body, {
    DateTime? now,
  }) async {
    final rawRedirects = body['redirect_uris'];
    if (rawRedirects is! List || rawRedirects.isEmpty) {
      return _oauthError(
        400,
        'invalid_redirect_uri',
        'redirect_uris must be a non-empty array of allowed redirect URIs.',
      );
    }
    if (rawRedirects.length > 10) {
      return _oauthError(
        400,
        'invalid_redirect_uri',
        'At most 10 redirect_uris may be registered per client.',
      );
    }

    final redirectUris = <String>[];
    for (final raw in rawRedirects) {
      if (raw is! String || !isAllowedRedirectUri(raw)) {
        return _oauthError(
          400,
          'invalid_redirect_uri',
          'Redirect URI "$raw" is not allowlisted. Supported hosts: Google Connected Apps (oauth-redirect*.googleusercontent.com) and localhost/127.0.0.1 loopback.',
        );
      }
      final trimmed = raw.trim();
      if (!redirectUris.contains(trimmed)) {
        redirectUris.add(trimmed);
      }
    }

    final rawName = body['client_name'];
    String clientName = 'MCP Client';
    if (rawName != null) {
      if (rawName is! String) {
        return _oauthError(
          400,
          'invalid_client_metadata',
          'client_name must be a string.',
        );
      }
      final trimmed = rawName.trim();
      if (trimmed.isNotEmpty) {
        if (trimmed.length > 120) {
          return _oauthError(
            400,
            'invalid_client_metadata',
            'client_name must be 120 characters or fewer.',
          );
        }
        clientName = trimmed;
      }
    }

    final rawAuthMethod = body['token_endpoint_auth_method'];
    String authMethod = 'none';
    if (rawAuthMethod != null) {
      if (rawAuthMethod is! String ||
          (rawAuthMethod != 'none' &&
              rawAuthMethod != 'client_secret_post' &&
              rawAuthMethod != 'client_secret_basic')) {
        return _oauthError(
          400,
          'invalid_client_metadata',
          'Unsupported token_endpoint_auth_method.',
        );
      }
      authMethod = rawAuthMethod;
    }

    final rawGrantTypes = body['grant_types'];
    var grantTypes = <String>['authorization_code', 'refresh_token'];
    if (rawGrantTypes != null) {
      if (rawGrantTypes is! List ||
          rawGrantTypes.isEmpty ||
          rawGrantTypes.any((e) => e is! String)) {
        return _oauthError(
          400,
          'invalid_client_metadata',
          'grant_types must be a non-empty array of strings.',
        );
      }
      final parsedGrants = <String>[];
      for (final gt in rawGrantTypes.cast<String>()) {
        if (gt != 'authorization_code' && gt != 'refresh_token') {
          return _oauthError(
            400,
            'invalid_client_metadata',
            'Unsupported grant_type "$gt".',
          );
        }
        if (!parsedGrants.contains(gt)) {
          parsedGrants.add(gt);
        }
      }
      if (!parsedGrants.contains('authorization_code')) {
        return _oauthError(
          400,
          'invalid_client_metadata',
          'grant_types must include "authorization_code".',
        );
      }
      grantTypes = parsedGrants;
    }

    final rawResponseTypes = body['response_types'];
    var responseTypes = <String>['code'];
    if (rawResponseTypes != null) {
      if (rawResponseTypes is! List ||
          rawResponseTypes.isEmpty ||
          rawResponseTypes.any((e) => e is! String)) {
        return _oauthError(
          400,
          'invalid_client_metadata',
          'response_types must be a non-empty array of strings.',
        );
      }
      final parsedResponses = <String>[];
      for (final rt in rawResponseTypes.cast<String>()) {
        if (rt != 'code') {
          return _oauthError(
            400,
            'invalid_client_metadata',
            'Unsupported response_type "$rt". Only "code" is supported.',
          );
        }
        if (!parsedResponses.contains(rt)) {
          parsedResponses.add(rt);
        }
      }
      responseTypes = parsedResponses;
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final clientId = 'neh_cli_${_randomToken(18)}';
    String? rawSecret;
    String? secretHash;
    if (authMethod != 'none') {
      rawSecret = 'neh_cs_${_randomToken(32)}';
      secretHash = sha256Hex(rawSecret);
    }

    final doc = <String, dynamic>{
      'clientId': clientId,
      'clientName': clientName,
      'redirectUris': redirectUris,
      'grantTypes': grantTypes,
      'responseTypes': responseTypes,
      'tokenEndpointAuthMethod': authMethod,
      if (secretHash != null) 'clientSecretHash': secretHash,
      'createdAt': effectiveNow.toIso8601String(),
    };

    await db.collection(colClients).doc(clientId).set(doc);

    return OAuthServiceResult(
      statusCode: 201,
      headers: _noStoreHeaders,
      jsonBody: {
        'client_id': clientId,
        if (rawSecret != null) 'client_secret': rawSecret,
        if (rawSecret != null) 'client_secret_expires_at': 0,
        'client_id_issued_at': effectiveNow.millisecondsSinceEpoch ~/ 1000,
        'client_name': clientName,
        'redirect_uris': redirectUris,
        'grant_types': grantTypes,
        'response_types': responseTypes,
        'token_endpoint_auth_method': authMethod,
      },
    );
  }

  /// Validates `GET /oauth/authorize` parameters, stores a server-verified
  /// short-lived authorization request under `oauthAuthRequests/{requestId}`,
  /// and returns a 302 redirect to `<origin>/oauth/consent?request_id=<id>`.
  Future<OAuthServiceResult> buildConsentRedirect({
    required String origin,
    required Map<String, dynamic> query,
    DateTime? now,
  }) async {
    final validation = await _validateAuthorizationRequest(
      origin: origin,
      params: query,
    );
    if (validation.error != null) {
      return validation.error!;
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final expiresAt = effectiveNow.add(authRequestTtl);
    final requestId = 'neh_req_${_randomToken(24)}';

    await db.collection(colAuthRequests).doc(requestId).set({
      'requestId': requestId,
      'clientId': validation.clientId!,
      'clientName': validation.clientName!,
      'redirectUri': validation.redirectUri!,
      'codeChallenge': validation.codeChallenge!,
      'codeChallengeMethod': 'S256',
      'scopes': validation.scopes!,
      if (validation.state != null && validation.state!.isNotEmpty)
        'state': validation.state!,
      if (validation.resource != null && validation.resource!.isNotEmpty)
        'resource': validation.resource!,
      'createdAt': effectiveNow.toIso8601String(),
      'expiresAt': expiresAt.toIso8601String(),
      'used': false,
    });

    final cleanOrigin = _normalizeOrigin(origin);
    final consentUri = Uri.parse('$cleanOrigin/oauth/consent')
        .replace(queryParameters: {'request_id': requestId});

    return OAuthServiceResult(
      statusCode: 302,
      redirectUrl: consentUri.toString(),
      headers: _noStoreHeaders,
    );
  }

  /// Returns authoritative, server-verified consent metadata for
  /// `GET /oauth/authorize/request?request_id=<id>` so the Flutter Web consent
  /// UI never trusts unsigned URL query parameters.
  Future<OAuthServiceResult> getAuthorizationRequest({
    required String requestId,
    DateTime? now,
  }) async {
    final cleanId = requestId.trim();
    if (cleanId.isEmpty || !_safeIdRe.hasMatch(cleanId)) {
      return _oauthError(
        400,
        'invalid_request',
        'A valid request_id is required.',
      );
    }

    final snap = await db.collection(colAuthRequests).doc(cleanId).get();
    if (!snap.exists || snap.data() == null) {
      return _oauthError(
        404,
        'invalid_request',
        'Authorization request not found or expired.',
      );
    }

    final data = snap.data()!;
    if (data['used'] == true) {
      return _oauthError(
        400,
        'invalid_request',
        'Authorization request has already been completed.',
      );
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final expiresAt = parseFlexibleDateTime(data['expiresAt']);
    if (expiresAt == null || !effectiveNow.isBefore(expiresAt)) {
      return _oauthError(
        400,
        'invalid_request',
        'Authorization request has expired. Please restart sign-in from your app.',
      );
    }

    final redirectUri = (data['redirectUri'] as String?) ?? '';
    final parsedRedirect = Uri.tryParse(redirectUri);
    final redirectHost = parsedRedirect?.host ?? redirectUri;

    return OAuthServiceResult(
      statusCode: 200,
      headers: _noStoreHeaders,
      jsonBody: {
        'request_id': cleanId,
        'client_id': data['clientId'],
        'client_name': data['clientName'],
        'redirect_uri': redirectUri,
        'redirect_host': redirectHost,
        'scopes': (data['scopes'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
        if (data['state'] != null) 'state': data['state'],
        if (data['resource'] != null) 'resource': data['resource'],
        'expires_at': expiresAt.toUtc().toIso8601String(),
      },
    );
  }

  /// Handles user consent decision from the Flutter Web `/oauth/consent` UI
  /// (`POST /oauth/approve`), consuming the server-stored `request_id`
  /// transactionally and minting a single-use PKCE-bound authorization code.
  Future<OAuthServiceResult> approveAuthorization({
    required String callerUid,
    required String origin,
    required Map<String, dynamic> body,
    DateTime? now,
  }) async {
    if (callerUid.trim().isEmpty) {
      return _oauthError(401, 'unauthorized', 'Valid user session required.');
    }

    final reqIdParam = _extractStringParam(body, 'request_id');
    if (reqIdParam.error != null) return reqIdParam.error!;
    final requestId = reqIdParam.value ?? '';
    if (requestId.isEmpty || !_safeIdRe.hasMatch(requestId)) {
      return _oauthError(
        400,
        'invalid_request',
        'A valid server-issued request_id is required.',
      );
    }

    final approvedRaw = body['approved'];
    if (approvedRaw != null && approvedRaw is! bool) {
      return _oauthError(
        400,
        'invalid_request',
        'approved must be a boolean.',
      );
    }
    final approved = approvedRaw is bool ? approvedRaw : false;

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final rawCode = 'neh_code_${_randomToken(32)}';
    final codeHash = sha256Hex(rawCode);
    final codeExpiresAt = effectiveNow.add(authCodeTtl);
    final authReqRef = db.collection(colAuthRequests).doc(requestId);

    return db.runTransaction<OAuthServiceResult>((tx) async {
      final reqSnap = await tx.get(authReqRef);
      if (!reqSnap.exists || reqSnap.data() == null) {
        return _oauthError(
          400,
          'invalid_request',
          'Authorization request not found or expired.',
        );
      }

      final reqData = Map<String, dynamic>.from(reqSnap.data()!);
      if (reqData['used'] == true) {
        return _oauthError(
          400,
          'invalid_request',
          'Authorization request has already been used.',
        );
      }

      final expiresAt = parseFlexibleDateTime(reqData['expiresAt']);
      if (expiresAt == null || !effectiveNow.isBefore(expiresAt)) {
        return _oauthError(
          400,
          'invalid_request',
          'Authorization request has expired.',
        );
      }

      final clientId = (reqData['clientId'] as String?) ?? '';
      final redirectUri = (reqData['redirectUri'] as String?) ?? '';
      final codeChallenge = (reqData['codeChallenge'] as String?) ?? '';
      final state = reqData['state'] as String?;
      final resource = reqData['resource'] as String?;
      final scopes = (reqData['scopes'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .where(supportedScopes.contains)
          .toList();

      if (clientId.isEmpty || redirectUri.isEmpty || codeChallenge.isEmpty) {
        return _oauthError(
          400,
          'invalid_request',
          'Corrupted authorization request.',
        );
      }

      final clientSnap = await tx.get(db.collection(colClients).doc(clientId));
      if (!clientSnap.exists || clientSnap.data() == null) {
        return _oauthError(400, 'invalid_client', 'Unknown client_id.');
      }
      final clientData = clientSnap.data()!;
      final registeredUris =
          (clientData['redirectUris'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList();
      if (!registeredUris.contains(redirectUri) ||
          !isAllowedRedirectUri(redirectUri)) {
        return _oauthError(
          400,
          'invalid_redirect_uri',
          'redirect_uri is no longer registered for this client.',
        );
      }

      if (resource != null &&
          resource.isNotEmpty &&
          !_isAllowedResource(resource, origin)) {
        return _oauthError(
          400,
          'invalid_target',
          'Requested resource does not match this server.',
        );
      }

      final authoritativeClientName =
          (clientData['clientName'] as String?) ?? 'MCP Client';

      // Mark authorization request consumed atomically.
      reqData['used'] = true;
      reqData['usedAt'] = effectiveNow.toIso8601String();
      reqData['uid'] = callerUid;
      reqData['approved'] = approved;
      tx.set(authReqRef, reqData);

      if (!approved) {
        final deniedUrl = _appendQueryParams(redirectUri, {
          'error': 'access_denied',
          'error_description': 'The user denied the authorization request.',
          if (state != null && state.isNotEmpty) 'state': state,
        });
        return OAuthServiceResult(
          statusCode: 200,
          headers: _noStoreHeaders,
          jsonBody: {'success': true, 'redirectUrl': deniedUrl},
        );
      }

      tx.set(db.collection(colCodes).doc(codeHash), {
        'uid': callerUid,
        'clientId': clientId,
        'clientName': authoritativeClientName,
        'redirectUri': redirectUri,
        'codeChallenge': codeChallenge,
        'codeChallengeMethod': 'S256',
        'scopes': scopes.isEmpty ? List<String>.from(supportedScopes) : scopes,
        if (resource != null && resource.isNotEmpty) 'resource': resource,
        'createdAt': effectiveNow.toIso8601String(),
        'expiresAt': codeExpiresAt.toIso8601String(),
        'used': false,
      });

      final callbackUrl = _appendQueryParams(redirectUri, {
        'code': rawCode,
        if (state != null && state.isNotEmpty) 'state': state,
      });

      return OAuthServiceResult(
        statusCode: 200,
        headers: _noStoreHeaders,
        jsonBody: {'success': true, 'redirectUrl': callbackUrl},
      );
    });
  }

  /// OAuth 2.1 Token Endpoint (`POST /oauth/token`) supporting
  /// `grant_type=authorization_code` (with mandatory PKCE `S256`) and
  /// `grant_type=refresh_token` (with Google Connected Apps persistent refresh tokens).
  Future<OAuthServiceResult> exchangeToken({
    required Map<String, dynamic> body,
    String? origin,
    String? basicClientId,
    String? basicClientSecret,
    DateTime? now,
  }) async {
    final grantTypeParam = _extractStringParam(body, 'grant_type');
    if (grantTypeParam.error != null) return grantTypeParam.error!;
    final bodyClientIdParam = _extractStringParam(body, 'client_id');
    if (bodyClientIdParam.error != null) return bodyClientIdParam.error!;
    final bodyClientSecretParam = _extractStringParam(body, 'client_secret');
    if (bodyClientSecretParam.error != null)
      return bodyClientSecretParam.error!;

    final dualAuthErr = _checkDualClientAuth(
      basicClientId: basicClientId,
      basicClientSecret: basicClientSecret,
      bodyClientId: bodyClientIdParam.value,
      bodyClientSecret: bodyClientSecretParam.value,
    );
    if (dualAuthErr != null) return dualAuthErr;

    final grantType = grantTypeParam.value ?? '';
    final clientId = basicClientId ?? bodyClientIdParam.value ?? '';
    final clientSecret = basicClientSecret ?? bodyClientSecretParam.value;

    if (grantType == 'authorization_code') {
      return _exchangeAuthorizationCode(
        body: body,
        origin: origin,
        clientId: clientId,
        clientSecret: clientSecret,
        now: now,
      );
    }
    if (grantType == 'refresh_token') {
      return _exchangeRefreshToken(
        body: body,
        origin: origin,
        clientId: clientId,
        clientSecret: clientSecret,
        now: now,
      );
    }
    return _oauthError(
      400,
      'unsupported_grant_type',
      'Supported grant_type values are authorization_code and refresh_token.',
    );
  }

  Future<OAuthServiceResult> _exchangeAuthorizationCode({
    required Map<String, dynamic> body,
    required String? origin,
    required String clientId,
    required String? clientSecret,
    DateTime? now,
  }) async {
    final codeParam = _extractStringParam(body, 'code');
    if (codeParam.error != null) return codeParam.error!;
    final redirectParam = _extractStringParam(body, 'redirect_uri');
    if (redirectParam.error != null) return redirectParam.error!;
    final verifierParam = _extractStringParam(body, 'code_verifier');
    if (verifierParam.error != null) return verifierParam.error!;
    final resourceParam = _extractStringParam(body, 'resource');
    if (resourceParam.error != null) return resourceParam.error!;

    final code = codeParam.value ?? '';
    final redirectUri = redirectParam.value ?? '';
    final codeVerifier = verifierParam.value ?? '';
    final requestedResource = resourceParam.value;

    if (code.isEmpty ||
        redirectUri.isEmpty ||
        codeVerifier.isEmpty ||
        clientId.isEmpty) {
      return _oauthError(
        400,
        'invalid_request',
        'code, redirect_uri, client_id, and code_verifier are required.',
      );
    }
    if (!_pkceVerifierRe.hasMatch(codeVerifier)) {
      return _oauthError(
        400,
        'invalid_grant',
        'Invalid PKCE code_verifier format.',
      );
    }
    if (requestedResource != null &&
        requestedResource.isNotEmpty &&
        origin != null &&
        !_isAllowedResource(requestedResource, origin)) {
      return _oauthError(
        400,
        'invalid_target',
        'Requested resource does not match this server.',
      );
    }

    final clientAuthError = await _verifyClientCredentials(
      clientId: clientId,
      clientSecret: clientSecret,
    );
    if (clientAuthError != null) return clientAuthError;

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final codeHash = sha256Hex(code);
    final codeRef = db.collection(colCodes).doc(codeHash);

    final rawAccessToken = 'neh_at_${_randomToken(32)}';
    final rawRefreshToken = 'neh_rt_${_randomToken(32)}';
    final accessHash = sha256Hex(rawAccessToken);
    final refreshHash = sha256Hex(rawRefreshToken);
    final tokenId = 'tok_${_randomToken(16)}';

    final accessExpiresAt = effectiveNow.add(accessTokenTtl);
    final refreshExpiresAt = effectiveNow.add(refreshTokenTtl);

    return db.runTransaction<OAuthServiceResult>((tx) async {
      final codeSnap = await tx.get(codeRef);
      if (!codeSnap.exists || codeSnap.data() == null) {
        return _oauthError(
          400,
          'invalid_grant',
          'Invalid or expired authorization code.',
        );
      }

      final data = Map<String, dynamic>.from(codeSnap.data()!);
      if (data['used'] == true) {
        // OAuth 2.1 §4.1.2 defense-in-depth: revoke tokens previously issued for
        // this authorization code on replay detection.
        final prevUid = (data['uid'] as String?) ?? '';
        final issuedTokenId = (data['issuedTokenId'] as String?) ?? '';
        if (prevUid.isNotEmpty && issuedTokenId.isNotEmpty) {
          final prevTokenRef = db
              .collection('users')
              .doc(prevUid)
              .collection(subcolUserTokens)
              .doc(issuedTokenId);
          final prevSnap = await tx.get(prevTokenRef);
          if (prevSnap.exists && prevSnap.data() != null) {
            final prevData = Map<String, dynamic>.from(prevSnap.data()!);
            final prevAccessHash = prevData['accessTokenHash'] as String?;
            final prevRefreshHash = prevData['refreshTokenHash'] as String?;
            prevData['revoked'] = true;
            prevData['revokedAt'] = effectiveNow.toIso8601String();
            tx.set(prevTokenRef, prevData);
            if (prevAccessHash != null && prevAccessHash.isNotEmpty) {
              tx.delete(db.collection(colAccessLookup).doc(prevAccessHash));
            }
            if (prevRefreshHash != null && prevRefreshHash.isNotEmpty) {
              tx.delete(db.collection(colRefreshLookup).doc(prevRefreshHash));
            }
          }
        }
        return _oauthError(
          400,
          'invalid_grant',
          'Authorization code has already been used.',
        );
      }

      final expiresAt = parseFlexibleDateTime(data['expiresAt']);
      if (expiresAt == null || !effectiveNow.isBefore(expiresAt)) {
        return _oauthError(
          400,
          'invalid_grant',
          'Authorization code has expired.',
        );
      }

      if (data['clientId'] != clientId || data['redirectUri'] != redirectUri) {
        return _oauthError(
          400,
          'invalid_grant',
          'Authorization code client_id or redirect_uri mismatch.',
        );
      }

      final boundResource = (data['resource'] as String?)?.trim();
      if (requestedResource != null &&
          requestedResource.isNotEmpty &&
          boundResource != null &&
          boundResource.isNotEmpty &&
          _normalizeOrigin(requestedResource) !=
              _normalizeOrigin(boundResource)) {
        return _oauthError(
          400,
          'invalid_target',
          'Requested resource does not match the authorized resource.',
        );
      }

      final storedChallenge = data['codeChallenge'] as String? ?? '';
      final computedChallenge = pkceS256Challenge(codeVerifier);
      if (!constantTimeEquals(computedChallenge, storedChallenge)) {
        return _oauthError(
          400,
          'invalid_grant',
          'PKCE code_verifier verification failed.',
        );
      }

      final uid = (data['uid'] as String?) ?? '';
      final clientName = (data['clientName'] as String?) ?? 'MCP Client';
      final scopes = (data['scopes'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
      final effectiveResource =
          (boundResource != null && boundResource.isNotEmpty)
              ? boundResource
              : (requestedResource != null && requestedResource.isNotEmpty
                  ? requestedResource
                  : null);

      // Consume single-use authorization code atomically.
      data['used'] = true;
      data['usedAt'] = effectiveNow.toIso8601String();
      data['issuedTokenId'] = tokenId;
      tx.set(codeRef, data);

      final userTokenRef = db
          .collection('users')
          .doc(uid)
          .collection(subcolUserTokens)
          .doc(tokenId);
      tx.set(userTokenRef, {
        'id': tokenId,
        'uid': uid,
        'grantType': 'oauth',
        'clientId': clientId,
        'clientName': clientName,
        'grantedScopes': scopes,
        'scopes': scopes,
        if (effectiveResource != null) 'resource': effectiveResource,
        'accessTokenHash': accessHash,
        'refreshTokenHash': refreshHash,
        'accessExpiresAt': accessExpiresAt.toIso8601String(),
        'refreshExpiresAt': refreshExpiresAt.toIso8601String(),
        'createdAt': effectiveNow.toIso8601String(),
        'lastUsedAt': effectiveNow.toIso8601String(),
        'revoked': false,
      });

      tx.set(db.collection(colAccessLookup).doc(accessHash), {
        'uid': uid,
        'tokenId': tokenId,
        'createdAt': effectiveNow.toIso8601String(),
      });
      tx.set(db.collection(colRefreshLookup).doc(refreshHash), {
        'uid': uid,
        'tokenId': tokenId,
        'createdAt': effectiveNow.toIso8601String(),
      });

      return OAuthServiceResult(
        statusCode: 200,
        headers: _noStoreHeaders,
        jsonBody: {
          'access_token': rawAccessToken,
          'token_type': 'Bearer',
          'expires_in': accessTokenTtl.inSeconds,
          'refresh_token': rawRefreshToken,
          'scope': scopes.join(' '),
        },
      );
    });
  }

  Future<OAuthServiceResult> _exchangeRefreshToken({
    required Map<String, dynamic> body,
    required String? origin,
    required String clientId,
    required String? clientSecret,
    DateTime? now,
  }) async {
    final refreshParam = _extractStringParam(body, 'refresh_token');
    if (refreshParam.error != null) return refreshParam.error!;
    final scopeParam = _extractStringParam(body, 'scope');
    if (scopeParam.error != null) return scopeParam.error!;
    final resourceParam = _extractStringParam(body, 'resource');
    if (resourceParam.error != null) return resourceParam.error!;

    final rawRefreshToken = refreshParam.value ?? '';
    if (rawRefreshToken.isEmpty) {
      return _oauthError(400, 'invalid_request', 'refresh_token is required.');
    }

    final requestedResource = resourceParam.value;
    if (requestedResource != null &&
        requestedResource.isNotEmpty &&
        origin != null &&
        !_isAllowedResource(requestedResource, origin)) {
      return _oauthError(
        400,
        'invalid_target',
        'Requested resource does not match this server.',
      );
    }

    final refreshHash = sha256Hex(rawRefreshToken);
    final refreshLookupRef = db.collection(colRefreshLookup).doc(refreshHash);
    final lookupSnap = await refreshLookupRef.get();
    if (!lookupSnap.exists || lookupSnap.data() == null) {
      return _oauthError(
        400,
        'invalid_grant',
        'Invalid or revoked refresh token.',
      );
    }

    final uid = (lookupSnap.data()!['uid'] as String?) ?? '';
    final tokenId = (lookupSnap.data()!['tokenId'] as String?) ?? '';
    if (uid.isEmpty || tokenId.isEmpty) {
      return _oauthError(400, 'invalid_grant', 'Invalid refresh token.');
    }

    final tokenRef = db
        .collection('users')
        .doc(uid)
        .collection(subcolUserTokens)
        .doc(tokenId);

    // Pre-read token to validate client credentials when client_id is present or required.
    final preSnap = await tokenRef.get();
    if (!preSnap.exists || preSnap.data() == null) {
      // User deleted session doc directly via Firestore; prune orphaned lookup.
      try {
        await refreshLookupRef.delete();
      } catch (_) {}
      return _oauthError(
        400,
        'invalid_grant',
        'Refresh token has been revoked.',
      );
    }
    final storedClientId = (preSnap.data()!['clientId'] as String?) ?? '';
    final effectiveClientId = clientId.isNotEmpty ? clientId : storedClientId;
    if (effectiveClientId != storedClientId) {
      return _oauthError(
        400,
        'invalid_grant',
        'Refresh token was issued to a different client.',
      );
    }

    final clientAuthError = await _verifyClientCredentials(
      clientId: storedClientId,
      clientSecret: clientSecret,
    );
    if (clientAuthError != null) return clientAuthError;

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final newAccessToken = 'neh_at_${_randomToken(32)}';
    final newAccessHash = sha256Hex(newAccessToken);
    final newAccessExpiresAt = effectiveNow.add(accessTokenTtl);
    final newRefreshExpiresAt = effectiveNow.add(refreshTokenTtl);

    final requestedScopeStr = scopeParam.value;

    return db.runTransaction<OAuthServiceResult>((tx) async {
      final tokenSnap = await tx.get(tokenRef);
      if (!tokenSnap.exists || tokenSnap.data() == null) {
        tx.delete(refreshLookupRef);
        return _oauthError(
          400,
          'invalid_grant',
          'Refresh token has been revoked.',
        );
      }

      final data = Map<String, dynamic>.from(tokenSnap.data()!);
      if (data['revoked'] == true) {
        return _oauthError(
          400,
          'invalid_grant',
          'Refresh token has been revoked.',
        );
      }

      final storedRefreshHash = data['refreshTokenHash'] as String? ?? '';
      if (!constantTimeEquals(storedRefreshHash, refreshHash)) {
        return _oauthError(400, 'invalid_grant', 'Invalid refresh token.');
      }

      final boundResource = (data['resource'] as String?)?.trim();
      if (requestedResource != null &&
          requestedResource.isNotEmpty &&
          boundResource != null &&
          boundResource.isNotEmpty &&
          _normalizeOrigin(requestedResource) !=
              _normalizeOrigin(boundResource)) {
        return _oauthError(
          400,
          'invalid_target',
          'Requested resource does not match the authorized resource.',
        );
      }

      final refreshExpiresAt = parseFlexibleDateTime(data['refreshExpiresAt']);
      if (refreshExpiresAt == null ||
          !effectiveNow.isBefore(refreshExpiresAt)) {
        return _oauthError(
          400,
          'invalid_grant',
          'Refresh token has expired.',
        );
      }

      // Preserve originally grantedScopes immutably so narrowed access-token
      // refreshes never permanently strip granted scopes on persistent links.
      final grantedScopesRaw = data['grantedScopes'] ?? data['scopes'];
      final grantedScopes = (grantedScopesRaw as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();
      var effectiveScopes = grantedScopes;

      if (requestedScopeStr != null && requestedScopeStr.isNotEmpty) {
        final requested = requestedScopeStr
            .split(RegExp(r'\s+'))
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList();
        if (requested.isEmpty ||
            requested.any((s) => !grantedScopes.contains(s))) {
          return _oauthError(
            400,
            'invalid_scope',
            'Requested scope exceeds originally granted scopes.',
          );
        }
        effectiveScopes = requested;
      }

      final oldAccessHash = data['accessTokenHash'] as String?;

      // Google Connected Apps persistent linking: keep the EXACT SAME refresh_token
      // while extending its server-side expiry and rotating only the short-lived access token.
      data['grantedScopes'] = grantedScopes;
      data['scopes'] = effectiveScopes;
      data['accessTokenHash'] = newAccessHash;
      data['accessExpiresAt'] = newAccessExpiresAt.toIso8601String();
      data['refreshExpiresAt'] = newRefreshExpiresAt.toIso8601String();
      data['lastUsedAt'] = effectiveNow.toIso8601String();
      tx.set(tokenRef, data);

      if (oldAccessHash != null && oldAccessHash.isNotEmpty) {
        tx.delete(db.collection(colAccessLookup).doc(oldAccessHash));
      }
      tx.set(db.collection(colAccessLookup).doc(newAccessHash), {
        'uid': uid,
        'tokenId': tokenId,
        'createdAt': effectiveNow.toIso8601String(),
      });

      return OAuthServiceResult(
        statusCode: 200,
        headers: _noStoreHeaders,
        jsonBody: {
          'access_token': newAccessToken,
          'token_type': 'Bearer',
          'expires_in': accessTokenTtl.inSeconds,
          'refresh_token': rawRefreshToken,
          'scope': effectiveScopes.join(' '),
        },
      );
    });
  }

  /// RFC 7009 Token Revocation (`POST /oauth/revoke`).
  /// Enforces confidential client authentication before revoking tokens issued
  /// to confidential clients, and returns HTTP 200 on unknown/revoked tokens.
  Future<OAuthServiceResult> revokeToken({
    required Map<String, dynamic> body,
    String? basicClientId,
    String? basicClientSecret,
    DateTime? now,
  }) async {
    final tokenParam = _extractStringParam(body, 'token');
    if (tokenParam.error != null) return tokenParam.error!;
    final bodyClientIdParam = _extractStringParam(body, 'client_id');
    if (bodyClientIdParam.error != null) return bodyClientIdParam.error!;
    final bodyClientSecretParam = _extractStringParam(body, 'client_secret');
    if (bodyClientSecretParam.error != null)
      return bodyClientSecretParam.error!;

    final dualAuthErr = _checkDualClientAuth(
      basicClientId: basicClientId,
      basicClientSecret: basicClientSecret,
      bodyClientId: bodyClientIdParam.value,
      bodyClientSecret: bodyClientSecretParam.value,
    );
    if (dualAuthErr != null) return dualAuthErr;

    final rawToken = tokenParam.value ?? '';
    if (rawToken.isEmpty) {
      return _oauthError(400, 'invalid_request', 'token is required.');
    }

    final clientId = basicClientId ?? bodyClientIdParam.value ?? '';
    final clientSecret = basicClientSecret ?? bodyClientSecretParam.value;
    if (clientId.isNotEmpty) {
      final authErr = await _verifyClientCredentials(
        clientId: clientId,
        clientSecret: clientSecret,
      );
      if (authErr != null) return authErr;
    }

    final hash = sha256Hex(rawToken);
    final accessSnap = await db.collection(colAccessLookup).doc(hash).get();
    final hasAccessLookup = accessSnap.exists && accessSnap.data() != null;
    final refreshSnap = hasAccessLookup
        ? null
        : await db.collection(colRefreshLookup).doc(hash).get();

    final lookupData = hasAccessLookup
        ? accessSnap.data()
        : (refreshSnap != null && refreshSnap.exists
            ? refreshSnap.data()
            : null);
    if (lookupData == null) {
      return const OAuthServiceResult(
        statusCode: 200,
        headers: _noStoreHeaders,
        jsonBody: {},
      );
    }

    final uid = (lookupData['uid'] as String?) ?? '';
    final tokenId = (lookupData['tokenId'] as String?) ?? '';
    if (uid.isEmpty || tokenId.isEmpty) {
      return const OAuthServiceResult(
        statusCode: 200,
        headers: _noStoreHeaders,
        jsonBody: {},
      );
    }

    final tokenRef = db
        .collection('users')
        .doc(uid)
        .collection(subcolUserTokens)
        .doc(tokenId);

    // Pre-check confidential client requirement per RFC 7009 §2.1: a confidential
    // client's token MUST NOT be revocable without authenticating that client.
    final preTokenSnap = await tokenRef.get();
    if (preTokenSnap.exists && preTokenSnap.data() != null) {
      final preData = preTokenSnap.data()!;
      final grantType = (preData['grantType'] as String?) ?? 'oauth';
      final storedClientId = (preData['clientId'] as String?) ?? '';
      if (grantType == 'oauth' && storedClientId.isNotEmpty) {
        final clientSnap =
            await db.collection(colClients).doc(storedClientId).get();
        if (clientSnap.exists && clientSnap.data() != null) {
          final authMethod =
              (clientSnap.data()!['tokenEndpointAuthMethod'] as String?) ??
                  'none';
          if (authMethod != 'none') {
            if (clientId.isEmpty || clientId != storedClientId) {
              return _oauthError(
                401,
                'invalid_client',
                'Client authentication is required to revoke tokens issued to a confidential client.',
              );
            }
            final authErr = await _verifyClientCredentials(
              clientId: storedClientId,
              clientSecret: clientSecret,
            );
            if (authErr != null) return authErr;
          }
        }
      }
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    await db.runTransaction<void>((tx) async {
      final tokenSnap = await tx.get(tokenRef);
      if (!tokenSnap.exists || tokenSnap.data() == null) {
        tx.delete(db.collection(colAccessLookup).doc(hash));
        tx.delete(db.collection(colRefreshLookup).doc(hash));
        return;
      }

      final data = Map<String, dynamic>.from(tokenSnap.data()!);
      if (clientId.isNotEmpty &&
          data['clientId'] != null &&
          data['clientId'] != clientId) {
        // RFC 7009: do not revoke another client's token.
        return;
      }

      final accessHash = data['accessTokenHash'] as String?;
      final refreshHash = data['refreshTokenHash'] as String?;

      data['revoked'] = true;
      data['revokedAt'] = effectiveNow.toIso8601String();
      tx.set(tokenRef, data);

      if (accessHash != null && accessHash.isNotEmpty) {
        tx.delete(db.collection(colAccessLookup).doc(accessHash));
      }
      if (refreshHash != null && refreshHash.isNotEmpty) {
        tx.delete(db.collection(colRefreshLookup).doc(refreshHash));
      }
    });

    return const OAuthServiceResult(
      statusCode: 200,
      headers: _noStoreHeaders,
      jsonBody: {},
    );
  }

  /// Creates a scoped Personal Access Token (`neh_pat_...`) for headless CLI /
  /// automation clients, managed in **Settings → AI / Connected Apps**.
  Future<OAuthServiceResult> createPersonalAccessToken({
    required String callerUid,
    required Map<String, dynamic> body,
    DateTime? now,
  }) async {
    if (callerUid.trim().isEmpty) {
      return _oauthError(401, 'unauthorized', 'Valid user session required.');
    }

    final nameParam = _extractStringParam(body, 'name');
    if (nameParam.error != null) return nameParam.error!;
    final effectiveName =
        (nameParam.value != null && nameParam.value!.isNotEmpty)
            ? nameParam.value!
            : 'Personal Access Token';
    if (effectiveName.length > 80) {
      return _oauthError(
        400,
        'invalid_request',
        'name must be 80 characters or fewer.',
      );
    }

    final rawScopes = body['scopes'];
    List<String> scopes = List<String>.from(supportedScopes);
    if (rawScopes != null) {
      if (rawScopes is! List ||
          rawScopes.isEmpty ||
          rawScopes.any((s) => s is! String)) {
        return _oauthError(
          400,
          'invalid_scope',
          'scopes must be a non-empty array of supported scope strings.',
        );
      }
      final requested = rawScopes.cast<String>().toSet().toList();
      if (requested.any((s) => !supportedScopes.contains(s))) {
        return _oauthError(
          400,
          'invalid_scope',
          'Unsupported scope requested. Supported: ${supportedScopes.join(', ')}.',
        );
      }
      scopes = requested;
    }

    final rawDays = body['expiresInDays'];
    var expiresInDays = 90;
    if (rawDays != null) {
      if (rawDays is! num || rawDays < 1 || rawDays > 365) {
        return _oauthError(
          400,
          'invalid_request',
          'expiresInDays must be between 1 and 365.',
        );
      }
      expiresInDays = rawDays.toInt();
    }

    final effectiveNow = (now ?? DateTime.now()).toUtc();
    final expiresAt = effectiveNow.add(Duration(days: expiresInDays));
    final rawToken = 'neh_pat_${_randomToken(32)}';
    final tokenHash = sha256Hex(rawToken);
    final tokenId = 'pat_${_randomToken(16)}';

    final tokenRef = db
        .collection('users')
        .doc(callerUid)
        .collection(subcolUserTokens)
        .doc(tokenId);

    await db.runTransaction<void>((tx) async {
      tx.set(tokenRef, {
        'id': tokenId,
        'uid': callerUid,
        'grantType': 'pat',
        'clientId': 'pat',
        'clientName': effectiveName,
        'grantedScopes': scopes,
        'scopes': scopes,
        'accessTokenHash': tokenHash,
        'accessExpiresAt': expiresAt.toIso8601String(),
        'createdAt': effectiveNow.toIso8601String(),
        'lastUsedAt': effectiveNow.toIso8601String(),
        'revoked': false,
      });
      tx.set(db.collection(colAccessLookup).doc(tokenHash), {
        'uid': callerUid,
        'tokenId': tokenId,
        'createdAt': effectiveNow.toIso8601String(),
      });
    });

    return OAuthServiceResult(
      statusCode: 201,
      headers: _noStoreHeaders,
      jsonBody: {
        'success': true,
        'tokenId': tokenId,
        'token': rawToken,
        'name': effectiveName,
        'scopes': scopes,
        'expiresAt': expiresAt.toIso8601String(),
      },
    );
  }

  /// Permanently revokes and deletes one of the caller's linked OAuth / PAT
  /// sessions (`users/{uid}/oauthTokens/{tokenId}`) plus its lookup indexes.
  Future<OAuthServiceResult> revokeUserSession({
    required String callerUid,
    required String tokenId,
  }) async {
    if (callerUid.trim().isEmpty) {
      return _oauthError(401, 'unauthorized', 'Valid user session required.');
    }
    final cleanId = tokenId.trim();
    if (cleanId.isEmpty || !_safeIdRe.hasMatch(cleanId)) {
      return _oauthError(
        400,
        'invalid_request',
        'tokenId must be a valid session identifier.',
      );
    }

    final tokenRef = db
        .collection('users')
        .doc(callerUid)
        .collection(subcolUserTokens)
        .doc(cleanId);

    await db.runTransaction<void>((tx) async {
      final snap = await tx.get(tokenRef);
      if (!snap.exists || snap.data() == null) return;
      final data = snap.data()!;
      final accessHash = data['accessTokenHash'] as String?;
      final refreshHash = data['refreshTokenHash'] as String?;
      tx.delete(tokenRef);
      if (accessHash != null && accessHash.isNotEmpty) {
        tx.delete(db.collection(colAccessLookup).doc(accessHash));
      }
      if (refreshHash != null && refreshHash.isNotEmpty) {
        tx.delete(db.collection(colRefreshLookup).doc(refreshHash));
      }
    });

    return const OAuthServiceResult(
      statusCode: 200,
      headers: _noStoreHeaders,
      jsonBody: {'success': true},
    );
  }

  /// Verifies an incoming `Authorization: Bearer <token>` header for `POST /mcp`.
  ///
  /// Supports OAuth 2.1 access tokens (`neh_at_*`), scoped PATs (`neh_pat_*`),
  /// and Firebase Auth ID tokens (fallback for direct authenticated clients).
  Future<McpAuthContext?> verifyMcpBearerToken({
    required String? bearerToken,
    AuthService? firebaseAuth,
    DateTime? now,
  }) async {
    if (bearerToken == null || bearerToken.trim().isEmpty) return null;
    final token = bearerToken.trim();
    final effectiveNow = (now ?? DateTime.now()).toUtc();

    if (token.startsWith('neh_at_') || token.startsWith('neh_pat_')) {
      final hash = sha256Hex(token);
      final lookupSnap = await db.collection(colAccessLookup).doc(hash).get();
      if (!lookupSnap.exists || lookupSnap.data() == null) return null;

      final uid = (lookupSnap.data()!['uid'] as String?) ?? '';
      final tokenId = (lookupSnap.data()!['tokenId'] as String?) ?? '';
      if (uid.isEmpty || tokenId.isEmpty) return null;

      final tokenRef = db
          .collection('users')
          .doc(uid)
          .collection(subcolUserTokens)
          .doc(tokenId);
      final tokenSnap = await tokenRef.get();
      if (!tokenSnap.exists || tokenSnap.data() == null) {
        // User deleted the session doc from Settings UI; prune stale lookup doc.
        try {
          await db.collection(colAccessLookup).doc(hash).delete();
        } catch (_) {}
        return null;
      }

      final data = tokenSnap.data()!;
      if (data['revoked'] == true) return null;

      final storedHash = data['accessTokenHash'] as String? ?? '';
      if (!constantTimeEquals(storedHash, hash)) return null;

      final expiresAt = parseFlexibleDateTime(data['accessExpiresAt']);
      if (expiresAt == null || !effectiveNow.isBefore(expiresAt)) {
        return null;
      }

      final scopes = (data['scopes'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .where(supportedScopes.contains)
          .toSet();
      final grantType = (data['grantType'] as String?) ?? 'oauth';

      // Best-effort throttled lastUsedAt update so Settings UI shows live activity.
      final lastUsedAt = parseFlexibleDateTime(data['lastUsedAt']);
      if (lastUsedAt == null ||
          effectiveNow.difference(lastUsedAt) >= lastUsedWriteThrottle) {
        try {
          await tokenRef.update({
            'lastUsedAt': effectiveNow.toIso8601String(),
          });
        } catch (_) {}
      }

      return McpAuthContext(
        uid: uid,
        scopes: scopes,
        authType: grantType == 'pat' ? 'pat' : 'oauth',
        clientId: data['clientId'] as String?,
        tokenId: tokenId,
      );
    }

    // Fallback: direct Firebase Auth Bearer ID token.
    try {
      if (firebaseAuth == null) return null;
      final decoded = await firebaseAuth.verifyIdToken(token);
      if (decoded.uid.isEmpty) return null;
      return McpAuthContext(
        uid: decoded.uid,
        scopes: supportedScopes.toSet(),
        authType: 'firebase',
      );
    } catch (_) {
      return null;
    }
  }

  /// Validates whether [rawUri] is an allowlisted OAuth 2.1 redirect URI.
  bool isAllowedRedirectUri(String rawUri) {
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) return false;
    if (_controlCharsRe.hasMatch(trimmed) || trimmed.contains('\\')) {
      return false;
    }

    // Reject any `@` inside the authority segment (including empty userinfo like `https://@host/r/x`).
    final schemeEnd = trimmed.indexOf('://');
    if (schemeEnd <= 0) return false;
    final afterScheme = trimmed.substring(schemeEnd + 3);
    final authorityEnd = afterScheme.indexOf(RegExp(r'[/?#]'));
    final rawAuthority = authorityEnd == -1
        ? afterScheme
        : afterScheme.substring(0, authorityEnd);
    if (rawAuthority.isEmpty || rawAuthority.contains('@')) {
      return false;
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) return false;
    if (uri.hasFragment || uri.userInfo.isNotEmpty) return false;

    // Guard against both raw and percent-encoded path traversal / separator injection.
    if (_encodedTraversalRe.hasMatch(uri.path)) return false;
    for (final segment in uri.pathSegments) {
      if (segment == '.' || segment == '..') return false;
    }

    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return false;

    // 1. Google Gemini Connected Apps Platform official redirect URIs.
    if (scheme == 'https' && _googleRedirectHostRe.hasMatch(host)) {
      if (uri.hasPort && uri.port != 443) return false;
      final segments = uri.pathSegments;
      if (segments.length < 2) return false;
      final prefix = segments[0];
      if (prefix != 'r' && prefix != 'a') return false;
      return segments[1].isNotEmpty;
    }

    // 2. RFC 8252 loopback redirect URIs for Gemini CLI, Antigravity, MCP Inspector.
    if (scheme == 'http' &&
        (host == 'localhost' || host == '127.0.0.1' || host == '::1')) {
      return true;
    }

    // 3. Optional extra HTTPS hosts configured via OAUTH_EXTRA_ALLOWED_REDIRECT_HOSTS.
    final extraEnv = extraAllowedRedirectHostsEnv ??
        getEnv('OAUTH_EXTRA_ALLOWED_REDIRECT_HOSTS');
    if (scheme == 'https' && extraEnv != null && extraEnv.trim().isNotEmpty) {
      if (uri.hasPort && uri.port != 443) return false;
      final allowed = extraEnv
          .split(',')
          .map((h) => h.trim().toLowerCase())
          .where((h) => h.isNotEmpty)
          .toSet();
      if (allowed.contains(host)) return true;
    }

    return false;
  }

  Future<
      ({
        OAuthServiceResult? error,
        String? clientId,
        String? clientName,
        String? redirectUri,
        String? codeChallenge,
        List<String>? scopes,
        String? state,
        String? resource,
      })> _validateAuthorizationRequest({
    required String origin,
    required Map<String, dynamic> params,
  }) async {
    ({
      OAuthServiceResult? error,
      String? clientId,
      String? clientName,
      String? redirectUri,
      String? codeChallenge,
      List<String>? scopes,
      String? state,
      String? resource,
    }) fail(OAuthServiceResult err) => (
          error: err,
          clientId: null,
          clientName: null,
          redirectUri: null,
          codeChallenge: null,
          scopes: null,
          state: null,
          resource: null,
        );

    final responseTypeParam = _extractStringParam(params, 'response_type');
    if (responseTypeParam.error != null) return fail(responseTypeParam.error!);
    final responseType = responseTypeParam.value ?? '';
    if (responseType != 'code') {
      return fail(
        _oauthError(
          400,
          'unsupported_response_type',
          'Only response_type=code is supported.',
        ),
      );
    }

    final clientIdParam = _extractStringParam(params, 'client_id');
    if (clientIdParam.error != null) return fail(clientIdParam.error!);
    final redirectParam = _extractStringParam(params, 'redirect_uri');
    if (redirectParam.error != null) return fail(redirectParam.error!);
    final challengeParam = _extractStringParam(params, 'code_challenge');
    if (challengeParam.error != null) return fail(challengeParam.error!);
    final methodParam = _extractStringParam(params, 'code_challenge_method');
    if (methodParam.error != null) return fail(methodParam.error!);
    final stateParam = _extractStringParam(params, 'state');
    if (stateParam.error != null) return fail(stateParam.error!);
    final resourceParam = _extractStringParam(params, 'resource');
    if (resourceParam.error != null) return fail(resourceParam.error!);
    final scopeParam = _extractStringParam(params, 'scope');
    if (scopeParam.error != null) return fail(scopeParam.error!);

    final clientId = clientIdParam.value ?? '';
    final redirectUri = redirectParam.value ?? '';
    final codeChallenge = challengeParam.value ?? '';
    final codeChallengeMethod = methodParam.value ?? '';
    final state = stateParam.value;
    final resource = resourceParam.value;

    if (clientId.isEmpty || redirectUri.isEmpty) {
      return fail(
        _oauthError(
          400,
          'invalid_request',
          'client_id and redirect_uri are required.',
        ),
      );
    }

    final clientSnap = await db.collection(colClients).doc(clientId).get();
    if (!clientSnap.exists || clientSnap.data() == null) {
      return fail(_oauthError(400, 'invalid_client', 'Unknown client_id.'));
    }

    final clientData = clientSnap.data()!;
    final registeredUris =
        (clientData['redirectUris'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
    if (!registeredUris.contains(redirectUri) ||
        !isAllowedRedirectUri(redirectUri)) {
      return fail(
        _oauthError(
          400,
          'invalid_redirect_uri',
          'redirect_uri does not match a registered URI for this client.',
        ),
      );
    }

    if (codeChallengeMethod != 'S256' ||
        !_pkceChallengeRe.hasMatch(codeChallenge)) {
      return fail(
        _oauthError(
          400,
          'invalid_request',
          'PKCE code_challenge_method=S256 and a valid code_challenge are required.',
        ),
      );
    }

    if (resource != null &&
        resource.isNotEmpty &&
        !_isAllowedResource(resource, origin)) {
      return fail(
        _oauthError(
          400,
          'invalid_target',
          'Requested resource "$resource" does not match this server.',
        ),
      );
    }

    final rawScope = scopeParam.value ?? '';
    List<String> scopes;
    if (rawScope.isEmpty) {
      scopes = List<String>.from(supportedScopes);
    } else {
      scopes = rawScope
          .split(RegExp(r'\s+'))
          .where((s) => s.isNotEmpty)
          .toSet()
          .toList();
      if (scopes.isEmpty || scopes.any((s) => !supportedScopes.contains(s))) {
        return fail(
          _oauthError(
            400,
            'invalid_scope',
            'Requested scope is not supported.',
          ),
        );
      }
    }

    final clientName = (clientData['clientName'] as String?) ?? 'MCP Client';
    return (
      error: null,
      clientId: clientId,
      clientName: clientName,
      redirectUri: redirectUri,
      codeChallenge: codeChallenge,
      scopes: scopes,
      state: state,
      resource: resource,
    );
  }

  Future<OAuthServiceResult?> _verifyClientCredentials({
    required String clientId,
    required String? clientSecret,
  }) async {
    final clientSnap = await db.collection(colClients).doc(clientId).get();
    if (!clientSnap.exists || clientSnap.data() == null) {
      return _oauthError(401, 'invalid_client', 'Unknown OAuth client.');
    }
    final data = clientSnap.data()!;
    final authMethod = (data['tokenEndpointAuthMethod'] as String?) ?? 'none';
    if (authMethod != 'none') {
      final expectedHash = data['clientSecretHash'] as String? ?? '';
      if (clientSecret == null ||
          clientSecret.isEmpty ||
          !constantTimeEquals(sha256Hex(clientSecret), expectedHash)) {
        return _oauthError(
          401,
          'invalid_client',
          'Invalid client_secret.',
        );
      }
    }
    return null;
  }

  static OAuthServiceResult? _checkDualClientAuth({
    required String? basicClientId,
    required String? basicClientSecret,
    required String? bodyClientId,
    required String? bodyClientSecret,
  }) {
    final hasBasic = basicClientId != null && basicClientId.isNotEmpty;
    final hasBodySecret =
        bodyClientSecret != null && bodyClientSecret.isNotEmpty;
    final hasBodyId = bodyClientId != null && bodyClientId.isNotEmpty;
    if (hasBasic && hasBodySecret) {
      return _oauthError(
        400,
        'invalid_request',
        'Do not supply client credentials in both Authorization Basic header and request body.',
      );
    }
    if (hasBasic && hasBodyId && bodyClientId != basicClientId) {
      return _oauthError(
        400,
        'invalid_request',
        'Conflicting client_id between Authorization Basic header and request body.',
      );
    }
    return null;
  }

  static ({String? value, OAuthServiceResult? error}) _extractStringParam(
    Map<String, dynamic> map,
    String key,
  ) {
    final raw = map[key];
    if (raw == null) return (value: null, error: null);
    if (raw is! String) {
      return (
        value: null,
        error: _oauthError(400, 'invalid_request', '$key must be a string.'),
      );
    }
    return (value: raw.trim(), error: null);
  }

  static bool _isAllowedResource(String resource, String origin) {
    final cleanOrigin = _normalizeOrigin(origin);
    final normalizedRes = _normalizeOrigin(resource);
    return normalizedRes == '$cleanOrigin/mcp' || normalizedRes == cleanOrigin;
  }

  String _randomToken(int byteLength) {
    final bytes = List<int>.generate(byteLength, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  static String sha256Hex(String input) {
    return sha256.convert(utf8.encode(input)).toString();
  }

  static String pkceS256Challenge(String verifier) {
    final digest = sha256.convert(utf8.encode(verifier)).bytes;
    return base64Url.encode(digest).replaceAll('=', '');
  }

  static bool constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    var diff = aBytes.length ^ bBytes.length;
    final len = aBytes.length < bBytes.length ? aBytes.length : bBytes.length;
    for (var i = 0; i < len; i++) {
      diff |= aBytes[i] ^ bBytes[i];
    }
    return diff == 0;
  }

  static String _normalizeOrigin(String origin) {
    final trimmed = origin.trim();
    return trimmed.endsWith('/')
        ? trimmed.substring(0, trimmed.length - 1)
        : trimmed;
  }

  static String _appendQueryParams(
    String baseUrl,
    Map<String, String> additions,
  ) {
    final uri = Uri.parse(baseUrl);
    final merged = <String, String>{...uri.queryParameters, ...additions};
    return uri.replace(queryParameters: merged).toString();
  }

  static OAuthServiceResult _oauthError(
    int statusCode,
    String error,
    String description,
  ) {
    return OAuthServiceResult(
      statusCode: statusCode,
      headers: _noStoreHeaders,
      jsonBody: {
        'error': error,
        'error_description': description,
      },
    );
  }
}
