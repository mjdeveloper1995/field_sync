import 'dart:async';

import 'protocol.dart';
import 'stored.dart';

/// Where the engine keeps its data on the device.
///
/// Every write happens inside [transaction]. To check your own store, run
/// `storeChecks` from `package:field_sync/testing.dart` against it.
abstract interface class SyncStore {
  /// Runs [body] so that either all of its writes are saved or none are.
  ///
  /// Transactions run one at a time. A transaction started inside another
  /// one joins it.
  Future<T> transaction<T>(Future<T> Function() body);

  /// Emits after every transaction that may have changed something. Must
  /// allow several listeners.
  Stream<void> get changes;

  /// Reads one record.
  Future<StoredRecord?> getRecord(RecordRef ref);

  /// Reads every record in [collection], in any order.
  Future<List<StoredRecord>> getRecords(String collection);

  /// Reads the records with a [StoredRecord.pending] change, from all
  /// collections, in any order.
  Future<List<StoredRecord>> getPendingRecords();

  /// Reads the records where [StoredRecord.isConflicted] is true, from all
  /// collections, in any order.
  Future<List<StoredRecord>> getConflictedRecords();

  /// Saves [record], replacing the one with the same ref.
  Future<void> putRecord(StoredRecord record);

  /// Removes a record if it exists.
  Future<void> removeRecord(RecordRef ref);

  /// Reads every file that waits to be uploaded, in any order.
  Future<List<StoredFile>> getFiles();

  /// Saves [file], replacing the one with the same id.
  Future<void> putFile(StoredFile file);

  /// Removes a file entry if it exists.
  Future<void> removeFile(String id);

  /// Reads the pull cursor.
  Future<String?> getCursor();

  /// Saves the pull cursor.
  Future<void> setCursor(String cursor);

  /// Removes everything: records, files and the cursor.
  Future<void> clear();

  /// Releases resources. The store can't be used afterwards.
  Future<void> close();
}

/// A [SyncStore] that forgets everything when the app closes. For tests and
/// demos.
class InMemorySyncStore implements SyncStore {
  final _changes = StreamController<void>.broadcast();
  final _zoneKey = Object();
  var _records = <RecordRef, StoredRecord>{};
  var _files = <String, StoredFile>{};
  String? _cursor;
  Future<void> _last = Future.value();

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<T> transaction<T>(Future<T> Function() body) async {
    if (Zone.current[_zoneKey] == true) return body();

    final previous = _last;
    final done = Completer<void>();
    _last = done.future;
    await previous;

    final (records, files, cursor) = ({..._records}, {..._files}, _cursor);
    try {
      final result = await runZoned(body, zoneValues: {_zoneKey: true});
      if (!_changes.isClosed) _changes.add(null);
      return result;
    } catch (_) {
      _records = records;
      _files = files;
      _cursor = cursor;
      rethrow;
    } finally {
      done.complete();
    }
  }

  @override
  Future<StoredRecord?> getRecord(RecordRef ref) async => _records[ref];

  @override
  Future<List<StoredRecord>> getRecords(String collection) async => [
    for (final r in _records.values)
      if (r.ref.collection == collection) r,
  ];

  @override
  Future<List<StoredRecord>> getPendingRecords() async => [
    for (final r in _records.values)
      if (r.pending != null) r,
  ];

  @override
  Future<List<StoredRecord>> getConflictedRecords() async => [
    for (final r in _records.values)
      if (r.isConflicted) r,
  ];

  @override
  Future<void> putRecord(StoredRecord record) async =>
      _records[record.ref] = record;

  @override
  Future<void> removeRecord(RecordRef ref) async => _records.remove(ref);

  @override
  Future<List<StoredFile>> getFiles() async => [..._files.values];

  @override
  Future<void> putFile(StoredFile file) async => _files[file.id] = file;

  @override
  Future<void> removeFile(String id) async => _files.remove(id);

  @override
  Future<String?> getCursor() async => _cursor;

  @override
  Future<void> setCursor(String cursor) async => _cursor = cursor;

  @override
  Future<void> clear() async {
    _records.clear();
    _files.clear();
    _cursor = null;
  }

  @override
  Future<void> close() => _changes.close();
}
