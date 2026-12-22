import 'dart:convert';
import 'dart:typed_data';

import '../json.dart';
import '../merge.dart';
import '../protocol.dart';

/// A server that follows the sync contract and keeps everything in memory.
///
/// Use it in tests, in a demo mode, or as a reference for a real server.
class InMemorySyncServer {
  /// Creates an empty server.
  ///
  /// [pageSize] is how many records one pull returns. [validate] may refuse
  /// a change by returning a reason.
  InMemorySyncServer({this.pageSize = 100, this.validate})
    : assert(pageSize > 0, 'pageSize must be positive');

  /// How many records one pull returns at most.
  final int pageSize;

  /// Returns why a change is refused, or `null` to allow it.
  final String? Function(PushRequest request)? validate;

  final _records = <RecordRef, SyncRecord>{};

  /// The position of each record's latest change.
  final _positions = <RecordRef, int>{};
  final _answers = <String, PushAccepted>{};
  final _files = <String, Uint8List>{};
  int _position = 0;

  /// Called after every change, for example to save [toJson] somewhere.
  void Function()? onChange;

  /// Every record, including deleted ones.
  Iterable<SyncRecord> get records => _records.values;

  /// The uploaded files by id.
  Map<String, Uint8List> get files => Map.unmodifiable(_files);

  /// The fields of a record, or `null` if it doesn't exist or was deleted.
  Fields? read(String collection, String id) {
    final record = _records[RecordRef(collection, id)];
    return record == null || record.deleted ? null : record.fields;
  }

  /// A transport that talks to this server.
  ///
  /// Everything goes through JSON, as it would over a real network.
  SyncTransport get transport => _InMemoryTransport(this);

  /// Applies a change, or reports a conflict if it was made on an old
  /// version. Throws a [SyncRejectedException] if the change is refused.
  PushResult push(PushRequest request) {
    if (_answers[request.idempotencyKey] case final answer?) return answer;
    if (validate?.call(request) case final reason?) {
      throw SyncRejectedException(reason);
    }

    final current = _records[request.ref];
    final version = current?.version ?? 0;
    if (request.baseVersion > version) {
      throw SyncRejectedException(
        '${request.ref} has no version ${request.baseVersion}',
      );
    }
    if (request.baseVersion < version) return PushConflict(current!);

    final patch = request.patch;
    return _answers[request.idempotencyKey] = PushAccepted(
      _write(request.ref, patch?.applyTo(current?.fields ?? const {})),
    );
  }

  /// Returns changes after [cursor], oldest first.
  PullPage pull(String? cursor) {
    final since = cursor == null ? 0 : int.parse(cursor);
    final changed = [
      for (final e in _positions.entries)
        if (e.value > since) e,
    ]..sort((a, b) => a.value.compareTo(b.value));
    final page = changed.take(pageSize).toList();
    return PullPage(
      records: [for (final e in page) _records[e.key]!],
      cursor: '${page.isEmpty ? since : page.last.value}',
      hasMore: changed.length > page.length,
    );
  }

  /// Saves an uploaded file.
  void putFile(String fileId, Uint8List bytes) {
    _files[fileId] = bytes;
    onChange?.call();
  }

  /// Changes some fields directly, as if someone else had done it. Creates
  /// the record if it doesn't exist.
  SyncRecord edit(
    String collection,
    String id,
    Map<String, Object?> changes, {
    Iterable<String> remove = const [],
  }) {
    final ref = RecordRef(collection, id);
    return _write(
      ref,
      FieldPatch(
        set: freezeFields(changes),
        unset: remove.toSet(),
      ).applyTo(_records[ref]?.fields ?? const {}),
    );
  }

  /// Deletes a record directly, as if someone else had done it.
  SyncRecord delete(String collection, String id) =>
      _write(RecordRef(collection, id), null);

  SyncRecord _write(RecordRef ref, Fields? fields) {
    final version = (_records[ref]?.version ?? 0) + 1;
    final record = fields == null
        ? SyncRecord.deleted(ref: ref, version: version)
        : SyncRecord(ref: ref, version: version, fields: fields);
    _records[ref] = record;
    _positions[ref] = ++_position;
    onChange?.call();
    return record;
  }

  /// The whole server state. Without [includeFiles] it stays small, but a
  /// server restored from it has no [files].
  Map<String, Object?> toJson({bool includeFiles = true}) => {
    'position': _position,
    'records': [
      for (final r in _records.values)
        {'position': _positions[r.ref], 'record': r.toJson()},
    ],
    'answers': {
      for (final e in _answers.entries) e.key: e.value.record.toJson(),
    },
    'files': {
      if (includeFiles)
        for (final e in _files.entries) e.key: base64Encode(e.value),
    },
  };

  /// Replaces the server state with one written by [toJson].
  void restore(Map<String, Object?> json) {
    _records.clear();
    _positions.clear();
    _answers.clear();
    _files.clear();
    _position = json['position']! as int;
    for (final item in json['records']! as List) {
      final entry = asObject(item);
      final record = SyncRecord.fromJson(asObject(entry['record']));
      _records[record.ref] = record;
      _positions[record.ref] = entry['position']! as int;
    }
    asObject(json['answers']).forEach((key, record) {
      _answers[key] = PushAccepted(SyncRecord.fromJson(asObject(record)));
    });
    asObject(json['files']).forEach((id, bytes) {
      _files[id] = base64Decode(bytes! as String);
    });
  }
}

class _InMemoryTransport implements SyncTransport {
  _InMemoryTransport(this._server);

  final InMemorySyncServer _server;

  static Map<String, Object?> _wire(Map<String, Object?> json) =>
      asObject(jsonDecode(jsonEncode(json)));

  @override
  Future<PushResult> push(PushRequest request) async {
    final result = _server.push(PushRequest.fromJson(_wire(request.toJson())));
    return PushResult.fromJson(_wire(result.toJson()));
  }

  @override
  Future<PullPage> pull(String? cursor) async =>
      PullPage.fromJson(_wire(_server.pull(cursor).toJson()));

  @override
  Future<void> uploadFile(String fileId, Uint8List bytes) async =>
      _server.putFile(fileId, bytes);
}
