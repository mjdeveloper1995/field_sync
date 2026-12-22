import 'json.dart';
import 'protocol.dart';

/// A change that is waiting to be sent.
class PendingPush {
  /// Creates a queue entry.
  const PendingPush({
    required this.order,
    required this.nextAttemptAt,
    this.attempts = 0,
    this.failed = false,
    this.lastError,
    this.request,
  });

  /// Reads the form written by [toJson].
  factory PendingPush.fromJson(Map<String, Object?> json) => PendingPush(
    order: json['order']! as int,
    nextAttemptAt: DateTime.parse(json['nextAttemptAt']! as String),
    attempts: json['attempts']! as int,
    failed: json['failed']! as bool,
    lastError: json['lastError'] as String?,
    request: json['request'] == null
        ? null
        : PushRequest.fromJson(asObject(json['request'])),
  );

  /// Changes are sent lowest first.
  final int order;

  /// Not sent before this time.
  final DateTime nextAttemptAt;

  /// How often sending has failed.
  final int attempts;

  /// Whether the engine gave up until someone steps in.
  final bool failed;

  /// Why the last attempt failed.
  final String? lastError;

  /// The request that was sent and has no answer yet. The server may or may
  /// not have applied it, so exactly this is sent again.
  final PushRequest? request;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'order': order,
    'nextAttemptAt': nextAttemptAt.toUtc().toIso8601String(),
    'attempts': attempts,
    'failed': failed,
    'lastError': lastError,
    'request': request?.toJson(),
  };
}

/// Everything a device knows about one record. This is what a store saves.
class StoredRecord {
  /// Creates a stored record.
  const StoredRecord({
    required this.ref,
    required this.version,
    required this.base,
    required this.local,
    this.remote,
    this.pending,
  });

  /// Reads the form written by [toJson].
  factory StoredRecord.fromJson(Map<String, Object?> json) {
    Fields? fields(String key) =>
        json[key] == null ? null : freezeFields(asObject(json[key]));
    return StoredRecord(
      ref: RecordRef(json['collection']! as String, json['id']! as String),
      version: json['version']! as int,
      base: fields('base'),
      local: fields('local'),
      remote: json['remote'] == null
          ? null
          : SyncRecord.fromJson(asObject(json['remote'])),
      pending: json['pending'] == null
          ? null
          : PendingPush.fromJson(asObject(json['pending'])),
    );
  }

  /// Which record this is.
  final RecordRef ref;

  /// The server version [base] belongs to, or 0 if it was never synced.
  final int version;

  /// The last server copy that was taken in, or `null` if the record does
  /// not exist there.
  final Fields? base;

  /// What the app sees, or `null` if it was deleted on this device.
  final Fields? local;

  /// A newer server copy that is not merged yet, because of a conflict or
  /// because [pending] still waits for an answer.
  final SyncRecord? remote;

  /// The queued change, if there is one.
  final PendingPush? pending;

  /// Whether this device has changes the server hasn't confirmed.
  bool get isDirty => !jsonEquals(base, local);

  /// Whether a person has to choose before this record can sync.
  bool get isConflicted => remote != null && pending?.request == null;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'collection': ref.collection,
    'id': ref.id,
    'version': version,
    'base': base,
    'local': local,
    'remote': remote?.toJson(),
    'pending': pending?.toJson(),
  };
}

/// A file waiting to be uploaded.
class StoredFile {
  /// Creates an upload entry.
  const StoredFile({
    required this.id,
    required this.ref,
    required this.order,
    required this.nextAttemptAt,
    this.attempts = 0,
    this.failed = false,
    this.lastError,
  });

  /// Reads the form written by [toJson].
  factory StoredFile.fromJson(Map<String, Object?> json) => StoredFile(
    id: json['id']! as String,
    ref: RecordRef(json['collection']! as String, json['record']! as String),
    order: json['order']! as int,
    nextAttemptAt: DateTime.parse(json['nextAttemptAt']! as String),
    attempts: json['attempts']! as int,
    failed: json['failed']! as bool,
    lastError: json['lastError'] as String?,
  );

  /// The file's id, chosen by the app.
  final String id;

  /// The record that needs this file.
  final RecordRef ref;

  /// Files are uploaded lowest first.
  final int order;

  /// Not uploaded before this time.
  final DateTime nextAttemptAt;

  /// How often uploading has failed.
  final int attempts;

  /// Whether the engine gave up until someone steps in.
  final bool failed;

  /// Why the last attempt failed.
  final String? lastError;

  /// The JSON form.
  Map<String, Object?> toJson() => {
    'id': id,
    'collection': ref.collection,
    'record': ref.id,
    'order': order,
    'nextAttemptAt': nextAttemptAt.toUtc().toIso8601String(),
    'attempts': attempts,
    'failed': failed,
    'lastError': lastError,
  };
}
