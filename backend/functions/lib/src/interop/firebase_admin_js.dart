export 'abstract_admin.dart';

import 'dart:convert';
import 'dart:js' as js;
import 'dart:js_util' as js_util;

import 'abstract_admin.dart';

js.JsObject? _adminInstance;
js.JsObject? _appModuleInstance;
js.JsObject? _firestoreModuleInstance;
js.JsObject? _authModuleInstance;
js.JsObject? _messagingModuleInstance;
dynamic _dbInstance;
dynamic _authInstance;
dynamic _messagingInstance;

js.JsObject _requireModule(String moduleName) {
  final require = js.context['require'];
  if (require == null) {
    throw StateError("Node 'require' is not available in current environment");
  }
  return js.context.callMethod('require', [moduleName]) as js.JsObject;
}

js.JsObject get _admin => _adminInstance ??= _requireModule('firebase-admin');

js.JsObject get _appModule {
  if (_appModuleInstance == null) {
    try {
      _appModuleInstance = _requireModule('firebase-admin/app');
    } catch (_) {
      _appModuleInstance = _admin;
    }
  }
  return _appModuleInstance!;
}

js.JsObject get _firestoreModule {
  if (_firestoreModuleInstance == null) {
    try {
      _firestoreModuleInstance = _requireModule('firebase-admin/firestore');
    } catch (_) {
      final fs = _admin['firestore'];
      if (fs is js.JsObject) {
        _firestoreModuleInstance = fs;
      } else {
        _firestoreModuleInstance = _admin;
      }
    }
  }
  return _firestoreModuleInstance!;
}

js.JsObject get _authModule {
  if (_authModuleInstance == null) {
    try {
      _authModuleInstance = _requireModule('firebase-admin/auth');
    } catch (_) {
      final auth = _admin['auth'];
      if (auth is js.JsObject) {
        _authModuleInstance = auth;
      } else {
        _authModuleInstance = _admin;
      }
    }
  }
  return _authModuleInstance!;
}

js.JsObject get _messagingModule {
  if (_messagingModuleInstance == null) {
    try {
      _messagingModuleInstance = _requireModule('firebase-admin/messaging');
    } catch (_) {
      final messaging = _admin['messaging'];
      if (messaging is js.JsObject) {
        _messagingModuleInstance = messaging;
      } else {
        _messagingModuleInstance = _admin;
      }
    }
  }
  return _messagingModuleInstance!;
}

void initializeFirebaseAdmin() {
  final apps = (_appModule.hasProperty('getApps')
          ? _appModule.callMethod('getApps') as List?
          : null) ??
      _appModule['apps'] as List? ??
      (_admin.hasProperty('getApps')
          ? _admin.callMethod('getApps') as List?
          : null) ??
      _admin['apps'] as List?;
  if (apps == null || apps.isEmpty) {
    if (_appModule.hasProperty('initializeApp')) {
      _appModule.callMethod('initializeApp');
    } else if (_admin.hasProperty('initializeApp')) {
      _admin.callMethod('initializeApp');
    }
  }
}

FirestoreDatabase getFirebaseAdminDb([dynamic jsDb]) {
  initializeFirebaseAdmin();
  if (jsDb != null) {
    return JsFirestoreDatabase(jsDb, _firestoreModule);
  }
  if (_dbInstance == null) {
    if (_firestoreModule.hasProperty('getFirestore')) {
      _dbInstance = _firestoreModule.callMethod('getFirestore');
    } else if (_admin.hasProperty('firestore')) {
      _dbInstance = _admin.callMethod('firestore');
    } else {
      throw StateError(
        'Neither getFirestore nor admin.firestore found in firebase-admin',
      );
    }
  }
  return JsFirestoreDatabase(_dbInstance!, _firestoreModule);
}

AuthService getFirebaseAdminAuth([dynamic jsAuth]) {
  if (jsAuth != null) {
    return JsAuthService(jsAuth);
  }
  initializeFirebaseAdmin();
  if (_authInstance == null) {
    if (_authModule.hasProperty('getAuth')) {
      _authInstance = _authModule.callMethod('getAuth');
    } else if (_admin.hasProperty('auth')) {
      _authInstance = _admin.callMethod('auth');
    } else {
      throw StateError(
        'Neither getAuth nor admin.auth found in firebase-admin',
      );
    }
  }
  return JsAuthService(_authInstance!);
}

MessagingService getFirebaseAdminMessaging([dynamic jsMessaging]) {
  if (jsMessaging != null) {
    return JsMessagingService(jsMessaging);
  }
  initializeFirebaseAdmin();
  if (_messagingInstance == null) {
    if (_messagingModule.hasProperty('getMessaging')) {
      _messagingInstance = _messagingModule.callMethod('getMessaging');
    } else if (_admin.hasProperty('messaging')) {
      _messagingInstance = _admin.callMethod('messaging');
    } else {
      throw StateError(
        'Neither getMessaging nor admin.messaging found in firebase-admin',
      );
    }
  }
  return JsMessagingService(_messagingInstance!);
}

void _ensureJsBridge() {
  if (js_util.hasProperty(
        js_util.globalThis,
        '__antigravity_store_unwrapped',
      ) ||
      js.context.hasProperty('__antigravity_store_unwrapped')) {
    return;
  }
  js.context.callMethod('eval', [
    '''
    (function() {
      var g = typeof globalThis !== 'undefined' ? globalThis : (typeof self !== 'undefined' ? self : global);
      g.__antigravity_unwrapped = null;
      g.__antigravity_store_unwrapped = function(target) {
        g.__antigravity_unwrapped = target;
      };
      g.__antigravity_json_stringify = function(target) {
        return JSON.stringify(target);
      };
    })();
    ''',
  ]);
}

dynamic _unwrapJsObject(dynamic obj) {
  if (obj is! js.JsObject) return obj;

  if (js_util.hasProperty(obj, '_jsObject')) {
    final raw = js_util.getProperty(obj, '_jsObject');
    if (raw != null) return raw;
  }

  _ensureJsBridge();
  if (js.context.hasProperty('__antigravity_store_unwrapped')) {
    js.context.callMethod('__antigravity_store_unwrapped', [obj]);
  } else if (js_util.hasProperty(
    js_util.globalThis,
    '__antigravity_store_unwrapped',
  )) {
    js_util.callMethod(js_util.globalThis, '__antigravity_store_unwrapped', [
      obj,
    ]);
  }
  final unwrapped =
      js_util.getProperty(js_util.globalThis, '__antigravity_unwrapped') ??
          (js.context.hasProperty('__antigravity_unwrapped')
              ? js.context['__antigravity_unwrapped']
              : null);
  js_util.setProperty(js_util.globalThis, '__antigravity_unwrapped', null);
  if (js.context.hasProperty('__antigravity_unwrapped')) {
    js.context['__antigravity_unwrapped'] = null;
  }
  return unwrapped ?? obj;
}

bool _isThenable(dynamic obj) {
  if (obj == null) return false;
  if (obj is String || obj is num || obj is bool) return false;
  try {
    if (obj is js.JsObject) {
      return obj.hasProperty('then');
    }
    return js_util.hasProperty(obj, 'then');
  } catch (_) {
    return false;
  }
}

Future<T> _safePromiseToFuture<T>(dynamic jsPromiseOrObject) {
  if (jsPromiseOrObject is Future<T>) return jsPromiseOrObject;
  if (jsPromiseOrObject is Future) return jsPromiseOrObject.then((v) => v as T);

  final unwrapped = _unwrapJsObject(jsPromiseOrObject);

  if (!_isThenable(unwrapped)) {
    throw StateError(
      'Expected a JavaScript Promise/thenable but received object without a "then" method: $unwrapped',
    );
  }

  return js_util.promiseToFuture<T>(unwrapped);
}

Future<T> safePromiseToFuture<T>(dynamic jsPromiseOrObject) =>
    _safePromiseToFuture<T>(jsPromiseOrObject);

dynamic _callJs(
  dynamic target,
  String method, [
  List<Object?> args = const [],
]) {
  if (target is js.JsObject) {
    return args.isEmpty
        ? target.callMethod(method)
        : target.callMethod(method, args);
  }
  return js_util.callMethod(target, method, args);
}

T? _getJsProp<T>(dynamic target, String property) {
  final dynamic val = target is js.JsObject
      ? target[property]
      : js_util.getProperty(target, property);
  return val as T?;
}

class JsFirestoreDatabase implements FirestoreDatabase {
  final dynamic _db;
  final js.JsObject _adminRef;

  JsFirestoreDatabase(this._db, this._adminRef);

  @override
  dynamic get rawDb => _db;

  @override
  CollectionReference collection(String path) {
    final col = _callJs(_db, 'collection', [path]);
    return JsCollectionReference(col, _adminRef);
  }

  @override
  Query collectionGroup(String collectionId) {
    final q = _callJs(_db, 'collectionGroup', [collectionId]);
    return JsQuery(q, _adminRef);
  }

  @override
  WriteBatch batch() {
    final b = _callJs(_db, 'batch');
    return JsWriteBatch(b, _adminRef);
  }

  @override
  Future<T> runTransaction<T>(
    Future<T> Function(FirestoreTransaction transaction) updateFunction,
  ) async {
    T? result;
    var hasResult = false;
    final promiseCtor = js.context['Promise'] as js.JsFunction;
    final callback = js.allowInterop((dynamic jsTx) {
      return js.JsObject(promiseCtor, [
        js.allowInterop((js.JsFunction resolve, js.JsFunction reject) {
          final tx = JsFirestoreTransaction(jsTx, _adminRef);
          updateFunction(tx).then(
            (val) {
              result = val;
              hasResult = true;
              resolve.apply([true]);
            },
            onError: (Object error, StackTrace _) {
              reject.apply([error.toString()]);
            },
          );
        }),
      ]);
    });
    final promise = _callJs(_db, 'runTransaction', [callback]);
    await _safePromiseToFuture(promise);
    if (!hasResult) {
      throw StateError('Firestore transaction completed without a result');
    }
    return result as T;
  }

  @override
  Future<void> recursiveDelete(DocumentReference ref) async {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    if (js_util.hasProperty(_db, 'recursiveDelete')) {
      final promise = _callJs(_db, 'recursiveDelete', [jsRef]);
      await _safePromiseToFuture(promise);
    } else {
      await ref.delete();
    }
  }
}

class JsFirestoreTransaction implements FirestoreTransaction {
  final dynamic _tx;
  final js.JsObject _adminRef;

  JsFirestoreTransaction(this._tx, this._adminRef);

  @override
  Future<DocumentSnapshot> get(DocumentReference ref) async {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    final promise = _callJs(_tx, 'get', [jsRef]);
    final snap = await _safePromiseToFuture(promise);
    return JsDocumentSnapshot(snap, _adminRef);
  }

  @override
  Future<QuerySnapshot> getQuery(Query query) async {
    final jsQuery = (query as JsQuery).rawQuery;
    final promise = _callJs(_tx, 'get', [jsQuery]);
    final snap = await _safePromiseToFuture(promise);
    return JsQuerySnapshot(snap, _adminRef);
  }

  @override
  void set(DocumentReference ref, Map<String, dynamic> data) {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    final converted = _convertMapForJs(data, _adminRef);
    _callJs(_tx, 'set', [jsRef, converted]);
  }

  @override
  void update(DocumentReference ref, Map<String, dynamic> data) {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    final converted = _convertMapForJs(data, _adminRef);
    _callJs(_tx, 'update', [jsRef, converted]);
  }

  @override
  void delete(DocumentReference ref) {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    _callJs(_tx, 'delete', [jsRef]);
  }
}

class JsCollectionReference extends JsQuery implements CollectionReference {
  JsCollectionReference(super.rawQuery, super.adminRef);

  @override
  DocumentReference doc([String? id]) {
    final docRef =
        id != null ? _callJs(rawQuery, 'doc', [id]) : _callJs(rawQuery, 'doc');
    return JsDocumentReference(docRef, adminRef);
  }
}

class JsQuery implements Query {
  final dynamic rawQuery;
  final js.JsObject adminRef;

  JsQuery(this.rawQuery, this.adminRef);

  @override
  Query where(String field, String op, dynamic value) {
    final jsVal = _convertValueForJs(value, adminRef);
    final nextQ = _callJs(rawQuery, 'where', [field, op, jsVal]);
    return JsQuery(nextQ, adminRef);
  }

  @override
  Query limit(int count) {
    final nextQ = _callJs(rawQuery, 'limit', [count]);
    return JsQuery(nextQ, adminRef);
  }

  @override
  Future<QuerySnapshot> get() async {
    final promise = _callJs(rawQuery, 'get');
    final snap = await _safePromiseToFuture(promise);
    return JsQuerySnapshot(snap, adminRef);
  }
}

class JsQuerySnapshot implements QuerySnapshot {
  final dynamic _snap;
  final js.JsObject _adminRef;

  JsQuerySnapshot(this._snap, this._adminRef);

  @override
  bool get empty => _getJsProp<bool>(_snap, 'empty') ?? true;

  @override
  int get size => _getJsProp<num>(_snap, 'size')?.toInt() ?? 0;

  @override
  List<DocumentSnapshot> get docs {
    final docsList = _getJsProp<List<dynamic>>(_snap, 'docs');
    if (docsList == null) return [];
    return docsList.map((d) => JsDocumentSnapshot(d, _adminRef)).toList();
  }
}

class JsDocumentReference implements DocumentReference {
  final dynamic rawJsRef;
  final js.JsObject adminRef;

  JsDocumentReference(this.rawJsRef, this.adminRef);

  @override
  String get id => _getJsProp<String>(rawJsRef, 'id') ?? '';

  @override
  CollectionReference collection(String path) {
    final col = _callJs(rawJsRef, 'collection', [path]);
    return JsCollectionReference(col, adminRef);
  }

  @override
  Future<DocumentSnapshot> get() async {
    final promise = _callJs(rawJsRef, 'get');
    final snap = await _safePromiseToFuture(promise);
    return JsDocumentSnapshot(snap, adminRef);
  }

  @override
  Future<void> set(Map<String, dynamic> data) async {
    final converted = _convertMapForJs(data, adminRef);
    final promise = _callJs(rawJsRef, 'set', [converted]);
    await _safePromiseToFuture(promise);
  }

  @override
  Future<void> update(Map<String, dynamic> data) async {
    final converted = _convertMapForJs(data, adminRef);
    final promise = _callJs(rawJsRef, 'update', [converted]);
    await _safePromiseToFuture(promise);
  }

  @override
  Future<void> delete() async {
    final promise = _callJs(rawJsRef, 'delete');
    await _safePromiseToFuture(promise);
  }
}

class JsDocumentSnapshot implements DocumentSnapshot {
  final dynamic _snap;
  final js.JsObject _adminRef;

  JsDocumentSnapshot(this._snap, this._adminRef);

  @override
  String get id => _getJsProp<String>(_snap, 'id') ?? '';

  @override
  bool get exists => _getJsProp<bool>(_snap, 'exists') ?? false;

  @override
  DocumentReference get ref {
    final rawRef = _getJsProp<dynamic>(_snap, 'ref');
    return JsDocumentReference(rawRef, _adminRef);
  }

  @override
  Map<String, dynamic>? data() {
    final rawData = _callJs(_snap, 'data');
    if (rawData == null) return null;
    final unwrapped = _unwrapJsObject(rawData);
    _ensureJsBridge();
    final jsonStr =
        js_util.hasProperty(js_util.globalThis, '__antigravity_json_stringify')
            ? js_util.callMethod(
                js_util.globalThis,
                '__antigravity_json_stringify',
                [unwrapped],
              ) as String?
            : (js.context.hasProperty('__antigravity_json_stringify')
                ? js.context.callMethod('__antigravity_json_stringify', [
                    unwrapped,
                  ]) as String?
                : js.context['JSON'].callMethod('stringify', [unwrapped])
                    as String?);
    if (jsonStr == null) return null;
    final decoded = jsonDecode(jsonStr);
    Map<String, dynamic>? resultMap;
    if (decoded is Map<String, dynamic>) {
      resultMap = decoded;
    } else if (decoded is Map) {
      resultMap = Map<String, dynamic>.from(decoded);
    }
    return resultMap;
  }
}

class JsWriteBatch implements WriteBatch {
  final dynamic _batch;
  final js.JsObject _adminRef;

  JsWriteBatch(this._batch, this._adminRef);

  @override
  void set(DocumentReference ref, Map<String, dynamic> data) {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    final converted = _convertMapForJs(data, _adminRef);
    _callJs(_batch, 'set', [jsRef, converted]);
  }

  @override
  void update(DocumentReference ref, Map<String, dynamic> data) {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    final converted = _convertMapForJs(data, _adminRef);
    _callJs(_batch, 'update', [jsRef, converted]);
  }

  @override
  void delete(DocumentReference ref) {
    final jsRef = (ref as JsDocumentReference).rawJsRef;
    _callJs(_batch, 'delete', [jsRef]);
  }

  @override
  Future<void> commit() async {
    final promise = _callJs(_batch, 'commit');
    await _safePromiseToFuture(promise);
  }
}

class JsAuthService implements AuthService {
  final dynamic _auth;

  JsAuthService(this._auth);

  @override
  Future<DecodedIdToken> verifyIdToken(String idToken) async {
    final promise = _callJs(_auth, 'verifyIdToken', [idToken]);
    final decoded = await _safePromiseToFuture(promise);
    final uid = _getJsProp<String>(decoded, 'uid') ?? '';
    final email = _getJsProp<String>(decoded, 'email');
    final admin = _getJsProp<bool>(decoded, 'admin');
    return DecodedIdToken(uid: uid, email: email, admin: admin);
  }

  @override
  Future<void> deleteUser(String uid) async {
    try {
      final promise = _callJs(_auth, 'deleteUser', [uid]);
      await _safePromiseToFuture(promise);
    } catch (e) {
      final code = js_util.getProperty(e, 'code');
      if (code == 'auth/user-not-found') {
        throw const FirebaseAuthException(
          code: 'auth/user-not-found',
          message: 'User not found',
        );
      }
      rethrow;
    }
  }
}

class JsMessagingService implements MessagingService {
  static const int _maxTokensPerMulticast = 500;
  final dynamic _messaging;

  JsMessagingService(this._messaging);

  static const Set<String> _staleTokenErrorCodes = {
    'messaging/registration-token-not-registered',
    'messaging/invalid-registration-token',
  };

  @override
  Future<FcmMulticastResult> sendEachForMulticast({
    required List<String> tokens,
    required String title,
    required String body,
    Map<String, String> data = const {},
    String? androidChannelId,
    String? apnsCategory,
  }) async {
    final cleanedTokens =
        tokens.map((t) => t.trim()).where((t) => t.isNotEmpty).toSet().toList();
    if (cleanedTokens.isEmpty) {
      return const FcmMulticastResult();
    }

    var totalSuccess = 0;
    var totalFailure = 0;
    final invalidTokens = <String>[];

    for (var start = 0;
        start < cleanedTokens.length;
        start += _maxTokensPerMulticast) {
      final end = (start + _maxTokensPerMulticast < cleanedTokens.length)
          ? start + _maxTokensPerMulticast
          : cleanedTokens.length;
      final batchTokens = cleanedTokens.sublist(start, end);

      // Use data-only + high-priority Android delivery for actionable partner
      // help requests (when androidChannelId is null) alongside an APNs alert
      // carrying `category` (without `content-available: 1` so iOS does not
      // trigger a duplicate background notification).
      final payloadMap = <String, dynamic>{
        'tokens': batchTokens,
        'data': <String, String>{
          'title': title,
          'body': body,
          ...data,
        },
        'android': <String, dynamic>{
          'priority': 'high',
          if (androidChannelId != null && androidChannelId.isNotEmpty)
            'notification': <String, dynamic>{
              'channelId': androidChannelId,
              'title': title,
              'body': body,
            },
        },
        'apns': <String, dynamic>{
          'headers': <String, dynamic>{'apns-priority': '10'},
          'payload': <String, dynamic>{
            'aps': <String, dynamic>{
              'alert': <String, dynamic>{
                'title': title,
                'body': body,
              },
              'sound': 'default',
              if (apnsCategory != null && apnsCategory.isNotEmpty)
                'category': apnsCategory,
            },
          },
        },
      };

      final jsPayload = js.JsObject.jsify(payloadMap);
      final promise = _callJs(_messaging, 'sendEachForMulticast', [jsPayload]);
      final result = await _safePromiseToFuture<dynamic>(promise);

      totalSuccess += _getJsProp<num>(result, 'successCount')?.toInt() ?? 0;
      totalFailure += _getJsProp<num>(result, 'failureCount')?.toInt() ?? 0;

      final responses = _getJsProp<List<dynamic>>(result, 'responses');
      if (responses != null) {
        for (var i = 0; i < responses.length && i < batchTokens.length; i++) {
          final item = responses[i];
          final ok = _getJsProp<bool>(item, 'success') ?? false;
          if (!ok) {
            final err = _getJsProp<dynamic>(item, 'error');
            final code = err != null ? _getJsProp<String>(err, 'code') : null;
            if (code != null && _staleTokenErrorCodes.contains(code)) {
              invalidTokens.add(batchTokens[i]);
            }
          }
        }
      }
    }

    return FcmMulticastResult(
      successCount: totalSuccess,
      failureCount: totalFailure,
      invalidTokens: invalidTokens,
    );
  }
}

js.JsObject? _getFieldValueClass(dynamic firestoreRef) {
  if (firestoreRef is js.JsObject) {
    if (firestoreRef.hasProperty('FieldValue')) {
      final fv = firestoreRef['FieldValue'];
      if (fv is js.JsObject) return fv;
    }
    if (firestoreRef.hasProperty('firestore')) {
      final fs = firestoreRef['firestore'];
      if (fs is js.JsObject && fs.hasProperty('FieldValue')) {
        final fv = fs['FieldValue'];
        if (fv is js.JsObject) return fv;
      }
    }
  }
  try {
    final module = _firestoreModule;
    if (module.hasProperty('FieldValue')) {
      final fv = module['FieldValue'];
      if (fv is js.JsObject) return fv;
    }
  } catch (_) {}
  return null;
}

js.JsObject? _getTimestampClass(dynamic firestoreRef) {
  if (firestoreRef is js.JsObject) {
    if (firestoreRef.hasProperty('Timestamp')) {
      final ts = firestoreRef['Timestamp'];
      if (ts is js.JsObject) return ts;
    }
    if (firestoreRef.hasProperty('firestore')) {
      final fs = firestoreRef['firestore'];
      if (fs is js.JsObject && fs.hasProperty('Timestamp')) {
        final ts = fs['Timestamp'];
        if (ts is js.JsObject) return ts;
      }
    }
  }
  try {
    final module = _firestoreModule;
    if (module.hasProperty('Timestamp')) {
      final ts = module['Timestamp'];
      if (ts is js.JsObject) return ts;
    }
  } catch (_) {}
  return null;
}

dynamic _convertValueForJs(
  dynamic value,
  dynamic firestoreRef, [
  js.JsObject? fieldValueClass,
  js.JsObject? timestampClass,
]) {
  fieldValueClass ??= _getFieldValueClass(firestoreRef);
  timestampClass ??= _getTimestampClass(firestoreRef);

  if (value == null) {
    return null;
  } else if (value is String || value is num || value is bool) {
    return value;
  } else if (value == FieldValue.deleteToken) {
    return fieldValueClass != null
        ? fieldValueClass.callMethod('delete')
        : null;
  } else if (value is DateTime) {
    if (timestampClass != null) {
      return timestampClass.callMethod('fromMillis', [
        value.millisecondsSinceEpoch,
      ]);
    }
    final dateObj = js.JsObject(js.context['Date'], [
      value.toUtc().toIso8601String(),
    ]);
    return dateObj;
  } else if (value is JsDocumentReference) {
    return value.rawJsRef;
  } else if (value is js.JsObject) {
    return value;
  } else if (value is Map<String, dynamic>) {
    return _convertMapForJs(value, firestoreRef);
  } else if (value is Map) {
    return _convertMapForJs(
      value.map((k, v) => MapEntry(k.toString(), v)),
      firestoreRef,
    );
  } else if (value is Iterable) {
    return js.JsArray.from(
      value.map(
        (item) => _convertValueForJs(
          item,
          firestoreRef,
          fieldValueClass,
          timestampClass,
        ),
      ),
    );
  } else {
    return value;
  }
}

dynamic _convertMapForJs(Map<String, dynamic> map, dynamic firestoreRef) {
  final fieldValueClass = _getFieldValueClass(firestoreRef);
  final timestampClass = _getTimestampClass(firestoreRef);
  final jsObj = js.JsObject(js.context['Object']);

  for (final entry in map.entries) {
    jsObj[entry.key] = _convertValueForJs(
      entry.value,
      firestoreRef,
      fieldValueClass,
      timestampClass,
    );
  }
  return jsObj;
}
