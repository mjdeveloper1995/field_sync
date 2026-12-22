import 'dart:typed_data';

import 'json.dart';
import 'merge.dart';

/// Points at one record: a collection name and an id.
class RecordRef {
  /// Creates a reference.
  const RecordRef(this.collection, this.id);

  /// The collection, such as `jobs`.
  final String collection;

  /// The id, unique within the collection.
  final String id;

  @override
  bool operator ==(Object other) =>
      other is RecordRef && other.collection == collection && other.id == id;

  @override
  int get hashCode => Object.hash(collection, id);

  @override
  String toString() => '$collection/$id';
}

/// A record as the server has it.
class SyncRecord {
  /// Creates a record.
  const SyncRecord({
    required this.ref,
    required this.version,
    required this.fields,
  }) : deleted = false;

  /// A record that was deleted on the server.
  const SyncRecord.deleted({required this.ref, required this.version})
    : fields = const {},
      deleted = true;

  /// Reads the form written by [toJson].
  factory SyncRecord.fromJson(Map<String, Object?> json) {
    final ref = RecordRef(json['collection']! as String, json['id']! as String);
    final version = json['version']! as int;
    return json['deleted'] == true
        ? SyncRecord.deleted(ref: ref, version: version)
        : SyncRecord(
            ref: ref,
            version: version,
            fields: freezeFields(asObject(json['fields'])),
          );
  }

  /// Which record this is.
  final RecordRef ref;

  /// Goes up with every accepted change. The first version is 1.
  final int version;

  /// The fields, empty for a deleted record.
  final Fields fields;

  /// Whether the record was deleted.
  final bool deleted;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'collection': ref.collection,
    'id': ref.id,
    'version': version,
    if (deleted) 'deleted': true else 'fields': fields,
  };

  @override
  String toString() =>
      'SyncRecord($ref v$version ${deleted ? 'deleted' : fields})';
}

/// One change sent to the server.
class PushRequest {
  /// Creates or updates a record.
  const PushRequest({
    required this.ref,
    required this.baseVersion,
    required this.idempotencyKey,
    required FieldPatch this.patch,
  });

  /// Deletes a record.
  const PushRequest.delete({
    required this.ref,
    required this.baseVersion,
    required this.idempotencyKey,
  }) : patch = null;

  /// Reads the form written by [toJson].
  factory PushRequest.fromJson(Map<String, Object?> json) {
    final ref = RecordRef(json['collection']! as String, json['id']! as String);
    final baseVersion = json['baseVersion']! as int;
    final key = json['idempotencyKey']! as String;
    return json['delete'] == true
        ? PushRequest.delete(
            ref: ref,
            baseVersion: baseVersion,
            idempotencyKey: key,
          )
        : PushRequest(
            ref: ref,
            baseVersion: baseVersion,
            idempotencyKey: key,
            patch: FieldPatch.fromJson(asObject(json['patch'])),
          );
  }

  /// Which record to change.
  final RecordRef ref;

  /// The server version this change was made on, or 0 for a new record.
  ///
  /// The server applies the change only if this is still its version.
  final int baseVersion;

  /// Identifies this request across retries.
  ///
  /// A response can get lost after the server saved the change. The server
  /// must answer a key it has already accepted with the same answer, and not
  /// apply the change again. The same key always carries the same change.
  final String idempotencyKey;

  /// What to change, or `null` to delete the record.
  final FieldPatch? patch;

  /// Whether this deletes the record.
  bool get isDelete => patch == null;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'collection': ref.collection,
    'id': ref.id,
    'baseVersion': baseVersion,
    'idempotencyKey': idempotencyKey,
    if (patch case final patch?) 'patch': patch.toJson() else 'delete': true,
  };

  @override
  String toString() =>
      'PushRequest($ref on v$baseVersion, ${patch ?? 'delete'})';
}

/// The server's answer to a [PushRequest].
sealed class PushResult {
  const PushResult(this.record);

  /// Reads the form written by [toJson].
  factory PushResult.fromJson(Map<String, Object?> json) {
    final record = SyncRecord.fromJson(asObject(json['record']));
    return switch (json['status']) {
      'accepted' => PushAccepted(record),
      'conflict' => PushConflict(record),
      final other => throw FormatException('Unknown push status: $other'),
    };
  }

  /// The server's copy of the record.
  final SyncRecord record;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'status': switch (this) {
      PushAccepted() => 'accepted',
      PushConflict() => 'conflict',
    },
    'record': record.toJson(),
  };
}

/// The change was saved. [record] is the record right after it.
final class PushAccepted extends PushResult {
  /// Creates the answer.
  const PushAccepted(super.record);
}

/// Someone else changed the record first, so nothing was saved. [record] is
/// the server's current copy.
final class PushConflict extends PushResult {
  /// Creates the answer.
  const PushConflict(super.record);
}

/// One page of changes from the server.
class PullPage {
  /// Creates a page.
  const PullPage({
    required this.records,
    required this.cursor,
    this.hasMore = false,
  });

  /// Reads the form written by [toJson].
  factory PullPage.fromJson(Map<String, Object?> json) => PullPage(
    records: [
      for (final r in json['records']! as List)
        SyncRecord.fromJson(asObject(r)),
    ],
    cursor: json['cursor']! as String,
    hasMore: json['hasMore'] == true,
  );

  /// Records that changed, including deleted ones.
  final List<SyncRecord> records;

  /// Where the next pull continues. Only the server knows what it means.
  final String cursor;

  /// Whether another page is ready now.
  final bool hasMore;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'records': [for (final r in records) r.toJson()],
    'cursor': cursor,
    'hasMore': hasMore,
  };
}

/// How the engine talks to your server.
///
/// Throw [SyncUnavailableException] or [SyncRejectedException] where they
/// fit. Any other error counts as a failed attempt and is retried with
/// backoff.
abstract interface class SyncTransport {
  /// Sends one change.
  Future<PushResult> push(PushRequest request);

  /// Fetches changes after [cursor], or from the start when it is `null`.
  Future<PullPage> pull(String? cursor);

  /// Uploads a file. Called again with the same [fileId] on a retry, so the
  /// server should overwrite.
  Future<void> uploadFile(String fileId, Uint8List bytes);
}

/// Syncing isn't possible right now and the request did not reach the server:
/// there is no network, or the user is signed out.
///
/// The pass stops and the change stays queued. This never counts as a failed
/// attempt.
class SyncUnavailableException implements Exception {
  /// Creates the exception.
  const SyncUnavailableException([this.message = 'No connection']);

  /// What went wrong.
  final String message;

  @override
  String toString() => message;
}

/// The server looked at the request and refused it, and sending the same
/// thing again won't help.
///
/// The change is kept and marked as failed at once, without retries.
class SyncRejectedException implements Exception {
  /// Creates the exception.
  const SyncRejectedException(this.message);

  /// What went wrong.
  final String message;

  @override
  String toString() => message;
}
