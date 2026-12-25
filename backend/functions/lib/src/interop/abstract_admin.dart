import 'dart:async';

/// Sentinel class for Firestore FieldValue operations.
class FieldValue {
  static const deleteToken = '__FIELD_VALUE_DELETE__';
  static dynamic delete() => deleteToken;
}

/// Firebase Auth error.
class FirebaseAuthException implements Exception {
  final String code;
  final String message;

  const FirebaseAuthException({required this.code, required this.message});

  @override
  String toString() => 'FirebaseAuthException($code): $message';
}

/// Decoded Firebase ID Token.
class DecodedIdToken {
  final String uid;
  final String? email;
  final bool? admin;

  const DecodedIdToken({required this.uid, this.email, this.admin});
}

/// Abstract Firebase Auth service.
abstract class AuthService {
  Future<DecodedIdToken> verifyIdToken(String idToken);
  Future<void> deleteUser(String uid);
}

/// Summary of an FCM multicast send operation, including any stale/unregistered
/// registration tokens that should be pruned from `users/{uid}/devices`.
class FcmMulticastResult {
  final int successCount;
  final int failureCount;
  final List<String> invalidTokens;

  const FcmMulticastResult({
    this.successCount = 0,
    this.failureCount = 0,
    this.invalidTokens = const [],
  });
}

/// Abstract Firebase Cloud Messaging (FCM) service wrapping
/// `firebase-admin/messaging`.
abstract class MessagingService {
  Future<FcmMulticastResult> sendEachForMulticast({
    required List<String> tokens,
    required String title,
    required String body,
    Map<String, String> data = const {},
    String? androidChannelId,
    String? apnsCategory,
  });
}

/// Abstract Firestore Database.
abstract class FirestoreDatabase {
  CollectionReference collection(String path);
  Query collectionGroup(String collectionId);
  WriteBatch batch();
  Future<T> runTransaction<T>(
    Future<T> Function(FirestoreTransaction transaction) updateFunction,
  );
  Future<void> recursiveDelete(DocumentReference ref);
  dynamic get rawDb => null;
}

/// Abstract Firestore Transaction supporting atomic read-check-write operations.
abstract class FirestoreTransaction {
  Future<DocumentSnapshot> get(DocumentReference ref);
  Future<QuerySnapshot> getQuery(Query query);
  void set(DocumentReference ref, Map<String, dynamic> data);
  void update(DocumentReference ref, Map<String, dynamic> data);
  void delete(DocumentReference ref);
}

/// Abstract Firestore Collection Reference.
abstract class CollectionReference extends Query {
  DocumentReference doc([String? id]);
}

/// Abstract Firestore Query.
abstract class Query {
  Query where(String field, String op, dynamic value);
  Query limit(int count);
  Future<QuerySnapshot> get();
}

/// Abstract Firestore Query Snapshot.
abstract class QuerySnapshot {
  bool get empty;
  int get size;
  List<DocumentSnapshot> get docs;
}

/// Abstract Firestore Document Reference.
abstract class DocumentReference {
  String get id;
  CollectionReference collection(String path);
  Future<DocumentSnapshot> get();
  Future<void> set(Map<String, dynamic> data);
  Future<void> update(Map<String, dynamic> data);
  Future<void> delete();
}

/// Abstract Firestore Document Snapshot.
abstract class DocumentSnapshot {
  String get id;
  bool get exists;
  Map<String, dynamic>? data();
  DocumentReference get ref;
}

/// Abstract Firestore WriteBatch.
abstract class WriteBatch {
  void set(DocumentReference ref, Map<String, dynamic> data);
  void update(DocumentReference ref, Map<String, dynamic> data);
  void delete(DocumentReference ref);
  Future<void> commit();
}

/// Commits [operations] across one or more Firestore [WriteBatch] instances,
/// chunked to at most [chunkSize] operations per batch (default 499).
Future<int> commitOperationsInChunks(
  FirestoreDatabase db,
  List<void Function(WriteBatch batch)> operations, {
  int chunkSize = 499,
}) async {
  if (operations.isEmpty) return 0;
  final effectiveChunkSize = chunkSize > 0 ? chunkSize : 499;
  var batchesCommitted = 0;
  for (var i = 0; i < operations.length; i += effectiveChunkSize) {
    final batch = db.batch();
    final end = (i + effectiveChunkSize < operations.length)
        ? i + effectiveChunkSize
        : operations.length;
    for (var j = i; j < end; j++) {
      operations[j](batch);
    }
    await batch.commit();
    batchesCommitted++;
  }
  return batchesCommitted;
}
