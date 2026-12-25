import 'dart:async';
import 'dart:convert';

import 'package:core/core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import 'app_logger.dart';
import 'auth_repository.dart';
import 'error_handler.dart';
import 'firestore_paths.dart';
import 'task_repository.dart';

/// Represents an active OAuth 2.1 linked app session or scoped Personal Access
/// Token stored under `users/{uid}/oauthTokens/{tokenId}`.
class ConnectedAppSession {
  final String id;
  final String clientId;
  final String clientName;
  final String grantType; // 'oauth' | 'pat'
  final List<String> scopes;
  final DateTime? createdAt;
  final DateTime? lastUsedAt;
  final DateTime? accessExpiresAt;
  final DateTime? refreshExpiresAt;
  final bool revoked;

  const ConnectedAppSession({
    required this.id,
    required this.clientId,
    required this.clientName,
    required this.grantType,
    required this.scopes,
    this.createdAt,
    this.lastUsedAt,
    this.accessExpiresAt,
    this.refreshExpiresAt,
    this.revoked = false,
  });

  bool get isPat => grantType == 'pat';

  /// Returns true when the credential can no longer be used (expired PAT
  /// access token or expired OAuth refresh token).
  bool isExpiredAt(DateTime now) {
    if (isPat) {
      return accessExpiresAt != null && !now.isBefore(accessExpiresAt!);
    }
    return refreshExpiresAt != null && !now.isBefore(refreshExpiresAt!);
  }

  factory ConnectedAppSession.fromMap(
    Map<String, dynamic> data, {
    required String id,
  }) {
    final rawScopes = data['scopes'] as List<dynamic>? ?? const [];
    return ConnectedAppSession(
      id: id,
      clientId: (data['clientId'] as String?) ?? '',
      clientName: (data['clientName'] as String?) ?? 'Connected App',
      grantType: (data['grantType'] as String?) ?? 'oauth',
      scopes: rawScopes.map((e) => e.toString()).toList(growable: false),
      createdAt: parseFlexibleDateTime(data['createdAt']),
      lastUsedAt: parseFlexibleDateTime(data['lastUsedAt']),
      accessExpiresAt: parseFlexibleDateTime(data['accessExpiresAt']),
      refreshExpiresAt: parseFlexibleDateTime(data['refreshExpiresAt']),
      revoked: data['revoked'] as bool? ?? false,
    );
  }
}

/// Authoritative, server-verified OAuth 2.1 authorization request details
/// returned by `GET /oauth/authorize/request?request_id=<id>`.
class OAuthAuthorizationRequestDetails {
  final String requestId;
  final String clientId;
  final String clientName;
  final String redirectUri;
  final String redirectHost;
  final List<String> scopes;
  final String? state;
  final String? resource;
  final DateTime? expiresAt;

  const OAuthAuthorizationRequestDetails({
    required this.requestId,
    required this.clientId,
    required this.clientName,
    required this.redirectUri,
    required this.redirectHost,
    required this.scopes,
    this.state,
    this.resource,
    this.expiresAt,
  });

  factory OAuthAuthorizationRequestDetails.fromJson(Map<String, dynamic> data) {
    final rawScopes = data['scopes'] as List<dynamic>? ?? const [];
    final redirectUri = (data['redirect_uri'] as String?) ?? '';
    final parsed = Uri.tryParse(redirectUri);
    return OAuthAuthorizationRequestDetails(
      requestId: (data['request_id'] as String?) ?? '',
      clientId: (data['client_id'] as String?) ?? '',
      clientName: (data['client_name'] as String?) ?? 'AI Assistant',
      redirectUri: redirectUri,
      redirectHost:
          (data['redirect_host'] as String?) ?? parsed?.host ?? redirectUri,
      scopes: rawScopes.map((e) => e.toString()).toList(growable: false),
      state: data['state'] as String?,
      resource: data['resource'] as String?,
      expiresAt: parseFlexibleDateTime(data['expires_at']),
    );
  }
}

/// Outcome of `GET /oauth/authorize/request?request_id=<id>`.
class OAuthRequestLookupResult {
  final bool success;
  final OAuthAuthorizationRequestDetails? details;
  final String? error;

  const OAuthRequestLookupResult({
    required this.success,
    this.details,
    this.error,
  });
}

/// Outcome of `POST /oauth/approve` from the Flutter Web `/oauth/consent` UI.
class OAuthApproveResult {
  final bool success;
  final String? redirectUrl;
  final String? error;

  const OAuthApproveResult({
    required this.success,
    this.redirectUrl,
    this.error,
  });
}

/// Outcome of `POST /oauth/pat` minting a scoped Personal Access Token.
class PersonalAccessTokenResult {
  final bool success;
  final String? tokenId;
  final String? token;
  final String? name;
  final List<String> scopes;
  final DateTime? expiresAt;
  final String? error;

  const PersonalAccessTokenResult({
    required this.success,
    this.tokenId,
    this.token,
    this.name,
    this.scopes = const [],
    this.expiresAt,
    this.error,
  });
}

/// Authenticated HTTPS client for OAuth 2.1 consent lookup
/// (`/oauth/authorize/request`), consent approval (`/oauth/approve`),
/// Personal Access Token creation (`/oauth/pat`), and session revocation
/// (`/oauth/sessions/{tokenId}`).
class ConnectedAppsClient {
  static const List<String> allScopes = [
    'mcp:read',
    'mcp:write',
    'mcp:partner_help',
  ];

  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final FirebaseAuth? _auth;
  final String? _baseOrigin;
  final AppLogger? _logger;
  final ErrorHandler? _errorHandler;

  ConnectedAppsClient({
    http.Client? httpClient,
    FirebaseAuth? auth,
    String? baseOrigin,
    AppLogger? logger,
    ErrorHandler? errorHandler,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _auth = auth,
       _baseOrigin = baseOrigin,
       _logger = logger,
       _errorHandler = errorHandler;

  /// Closes the internally constructed [http.Client] if owned by this instance.
  void dispose() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }

  /// Resolves the public Firebase Hosting origin serving `/mcp` and `/oauth/*`.
  String resolveBaseOrigin() {
    final override = _baseOrigin;
    if (override != null && override.trim().isNotEmpty) {
      final clean = override.trim();
      return clean.endsWith('/') ? clean.substring(0, clean.length - 1) : clean;
    }

    if (kIsWeb) {
      final origin = Uri.base.origin;
      if (origin.startsWith('http://') || origin.startsWith('https://')) {
        return origin.endsWith('/')
            ? origin.substring(0, origin.length - 1)
            : origin;
      }
    }

    var projectId = 'nothing-ever-happens-dev';
    try {
      if (Firebase.apps.isNotEmpty) {
        projectId = Firebase.app().options.projectId;
      }
    } catch (_) {}

    return 'https://$projectId.web.app';
  }

  /// Canonical Streamable HTTP MCP server URL to paste into Gemini Connected
  /// Apps, Gemini CLI, or Antigravity.
  String resolveMcpEndpointUrl() => '${resolveBaseOrigin()}/mcp';

  /// Fetches server-verified OAuth consent details for a `request_id` issued
  /// by `GET /oauth/authorize`.
  Future<OAuthRequestLookupResult> fetchAuthorizationRequest(
    String requestId,
  ) async {
    final cleanId = requestId.trim();
    if (cleanId.isEmpty) {
      return const OAuthRequestLookupResult(
        success: false,
        error: 'Missing authorization request_id.',
      );
    }
    try {
      final uri = Uri.parse(
        '${resolveBaseOrigin()}/oauth/authorize/request',
      ).replace(queryParameters: {'request_id': cleanId});
      final response = await _httpClient
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 15));

      Map<String, dynamic>? decoded;
      if (response.body.trim().isNotEmpty) {
        try {
          final parsed = jsonDecode(response.body);
          if (parsed is Map) decoded = Map<String, dynamic>.from(parsed);
        } catch (_) {}
      }

      if (response.statusCode >= 200 &&
          response.statusCode < 300 &&
          decoded != null &&
          decoded['client_id'] is String) {
        return OAuthRequestLookupResult(
          success: true,
          details: OAuthAuthorizationRequestDetails.fromJson(decoded),
        );
      }

      return OAuthRequestLookupResult(
        success: false,
        error:
            (decoded?['error_description'] as String?) ??
            (decoded?['error'] as String?) ??
            'Authorization request is invalid or expired (HTTP ${response.statusCode}).',
      );
    } catch (e, st) {
      _logger?.warning(
        'connected_apps',
        'Lookup for /oauth/authorize/request failed: $e',
      );
      _errorHandler?.report(e, stackTrace: st);
      return const OAuthRequestLookupResult(
        success: false,
        error: 'Unable to verify authorization request. Please try again.',
      );
    }
  }

  /// Submits the user's Approve/Deny decision for a server-issued [requestId]
  /// on `/oauth/consent` and returns the callback `redirectUrl`.
  Future<OAuthApproveResult> approveAuthorization({
    required String requestId,
    required bool approved,
  }) async {
    final res = await _authorizedRequest(
      method: 'POST',
      path: '/oauth/approve',
      body: {'request_id': requestId, 'approved': approved},
    );
    if (res == null) {
      return const OAuthApproveResult(
        success: false,
        error: 'Unable to reach authorization server. Please try again.',
      );
    }
    final data = res.json;
    if (res.statusCode >= 200 &&
        res.statusCode < 300 &&
        data?['redirectUrl'] is String) {
      return OAuthApproveResult(
        success: true,
        redirectUrl: data!['redirectUrl'] as String,
      );
    }
    return OAuthApproveResult(
      success: false,
      error:
          (data?['error_description'] as String?) ??
          (data?['error'] as String?) ??
          'Authorization request failed (HTTP ${res.statusCode}).',
    );
  }

  /// Mints a scoped Personal Access Token (`neh_pat_*`) shown once to the user.
  Future<PersonalAccessTokenResult> createPersonalAccessToken({
    required String name,
    required List<String> scopes,
    int expiresInDays = 90,
  }) async {
    final res = await _authorizedRequest(
      method: 'POST',
      path: '/oauth/pat',
      body: {'name': name, 'scopes': scopes, 'expiresInDays': expiresInDays},
    );
    if (res == null) {
      return const PersonalAccessTokenResult(
        success: false,
        error: 'Unable to reach server to create token.',
      );
    }
    final data = res.json;
    if (res.statusCode >= 200 &&
        res.statusCode < 300 &&
        data?['token'] is String) {
      return PersonalAccessTokenResult(
        success: true,
        tokenId: data!['tokenId'] as String?,
        token: data['token'] as String,
        name: data['name'] as String?,
        scopes: (data['scopes'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(),
        expiresAt: parseFlexibleDateTime(data['expiresAt']),
      );
    }
    return PersonalAccessTokenResult(
      success: false,
      error:
          (data?['error_description'] as String?) ??
          (data?['error'] as String?) ??
          'Failed to create token (HTTP ${res.statusCode}).',
    );
  }

  /// Revokes a linked OAuth session or PAT via Cloud Functions (cleaning up
  /// both `users/{uid}/oauthTokens/{tokenId}` and backend lookup indexes).
  Future<bool> revokeSession(String tokenId) async {
    final encodedId = Uri.encodeComponent(tokenId);
    final res = await _authorizedRequest(
      method: 'DELETE',
      path: '/oauth/sessions/$encodedId',
    );
    return res != null && res.statusCode >= 200 && res.statusCode < 300;
  }

  Future<({int statusCode, Map<String, dynamic>? json})?> _authorizedRequest({
    required String method,
    required String path,
    Map<String, dynamic>? body,
  }) async {
    try {
      User? user;
      if (_auth != null) {
        user = _auth.currentUser;
      } else {
        try {
          user = FirebaseAuth.instance.currentUser;
        } catch (_) {}
      }
      if (user == null) {
        return (
          statusCode: 401,
          json: {'error': 'unauthorized', 'error_description': 'Not signed in'},
        );
      }

      final idToken = await user.getIdToken();
      if (idToken == null || idToken.isEmpty) {
        return (
          statusCode: 401,
          json: {
            'error': 'unauthorized',
            'error_description': 'Unable to acquire Firebase ID token',
          },
        );
      }

      var response = await _sendHttp(method, path, idToken, body);
      if (response.statusCode == 401) {
        final refreshed = await user.getIdToken(true);
        if (refreshed != null && refreshed.isNotEmpty) {
          response = await _sendHttp(method, path, refreshed, body);
        }
      }

      Map<String, dynamic>? decoded;
      if (response.body.trim().isNotEmpty) {
        try {
          final parsed = jsonDecode(response.body);
          if (parsed is Map) decoded = Map<String, dynamic>.from(parsed);
        } catch (_) {}
      }
      return (statusCode: response.statusCode, json: decoded);
    } catch (e, st) {
      _logger?.warning('connected_apps', 'Request to $path failed: $e');
      _errorHandler?.report(e, stackTrace: st);
      return null;
    }
  }

  Future<http.Response> _sendHttp(
    String method,
    String path,
    String idToken,
    Map<String, dynamic>? body,
  ) {
    final uri = Uri.parse('${resolveBaseOrigin()}$path');
    final headers = <String, String>{
      'Authorization': 'Bearer $idToken',
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
    };
    if (method == 'DELETE') {
      return _httpClient
          .delete(uri, headers: headers)
          .timeout(const Duration(seconds: 15));
    }
    return _httpClient
        .post(
          uri,
          headers: headers,
          body: body != null ? jsonEncode(body) : null,
        )
        .timeout(const Duration(seconds: 15));
  }
}

final connectedAppsClientProvider = Provider<ConnectedAppsClient>((ref) {
  final client = ConnectedAppsClient(
    logger: ref.watch(appLoggerProvider),
    errorHandler: ref.read(errorHandlerProvider),
  );
  ref.onDispose(client.dispose);
  return client;
});

/// Live stream of active (non-revoked) OAuth 2.1 linked apps & PATs for the
/// current user from `users/{uid}/oauthTokens`.
final connectedAppSessionsProvider = StreamProvider<List<ConnectedAppSession>>((
  ref,
) {
  final firestore = ref.watch(firestoreProvider);
  final user = ref.watch(authStateProvider).value;
  if (firestore == null || user == null) {
    return Stream.value(const []);
  }
  return firestore
      .collection(FirestorePaths.users)
      .doc(user.uid)
      .collection(FirestorePaths.oauthTokens)
      .snapshots()
      .map((snapshot) {
        final sessions =
            snapshot.docs
                .map(
                  (doc) => ConnectedAppSession.fromMap(doc.data(), id: doc.id),
                )
                .where((s) => !s.revoked)
                .toList()
              ..sort((a, b) {
                final aTime =
                    a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
                final bTime =
                    b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
                return bTime.compareTo(aTime);
              });
        return sessions;
      });
});
