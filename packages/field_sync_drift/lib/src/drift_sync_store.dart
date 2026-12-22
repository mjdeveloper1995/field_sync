import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:field_sync/field_sync.dart';

/// A [SyncStore] that saves to SQLite.
///
/// Give it a database file of its own, separate from your app's other
/// databases:
///
/// ```dart
/// // In a Flutter app, with package:drift_flutter:
/// final store = DriftSyncStore(driftDatabase(name: 'sync'));
/// ```
///
/// Open each file only once at a time. Another [DriftSyncStore] on the same
/// file would not notice changes made by this one.
class DriftSyncStore implements SyncStore {
  /// Opens the database behind [executor] and creates the tables if needed.
  DriftSyncStore(QueryExecutor executor) : _db = _SyncDatabase(executor);

  final _SyncDatabase _db;
  final _changes = StreamController<void>.broadcast();
  final _zoneKey = Object();

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<T> transaction<T>(Future<T> Function() body) async {
    if (Zone.current[_zoneKey] == true) return body();
    final result = await runZoned(
      () => _db.transaction(body),
      zoneValues: {_zoneKey: true},
    );
    if (!_changes.isClosed) _changes.add(null);
    return result;
  }

  @override
  Future<StoredRecord?> getRecord(RecordRef ref) async {
    final rows = await _records('WHERE collection = ? AND id = ?', [
      ref.collection,
      ref.id,
    ]);
    return rows.firstOrNull;
  }

  @override
  Future<List<StoredRecord>> getRecords(String collection) =>
      _records('WHERE collection = ?', [collection]);

  @override
  Future<List<StoredRecord>> getPendingRecords() =>
      _records('WHERE is_pending = 1');

  @override
  Future<List<StoredRecord>> getConflictedRecords() =>
      _records('WHERE is_conflicted = 1');

  Future<List<StoredRecord>> _records(
    String where, [
    List<String> arguments = const [],
  ]) async {
    final rows = await _db
        .customSelect(
          'SELECT data FROM sync_records $where',
          variables: [for (final a in arguments) Variable.withString(a)],
        )
        .get();
    return [
      for (final row in rows)
        StoredRecord.fromJson(_decode(row.read<String>('data'))),
    ];
  }

  @override
  Future<void> putRecord(StoredRecord record) => _db.customStatement(
    'INSERT OR REPLACE INTO sync_records '
    '(collection, id, is_pending, is_conflicted, data) VALUES (?, ?, ?, ?, ?)',
    [
      record.ref.collection,
      record.ref.id,
      if (record.pending != null) 1 else 0,
      if (record.isConflicted) 1 else 0,
      jsonEncode(record.toJson()),
    ],
  );

  @override
  Future<void> removeRecord(RecordRef ref) => _db.customStatement(
    'DELETE FROM sync_records WHERE collection = ? AND id = ?',
    [ref.collection, ref.id],
  );

  @override
  Future<List<StoredFile>> getFiles() async {
    final rows = await _db.customSelect('SELECT data FROM sync_files').get();
    return [
      for (final row in rows)
        StoredFile.fromJson(_decode(row.read<String>('data'))),
    ];
  }

  @override
  Future<void> putFile(StoredFile file) => _db.customStatement(
    'INSERT OR REPLACE INTO sync_files (id, data) VALUES (?, ?)',
    [file.id, jsonEncode(file.toJson())],
  );

  @override
  Future<void> removeFile(String id) =>
      _db.customStatement('DELETE FROM sync_files WHERE id = ?', [id]);

  @override
  Future<String?> getCursor() async {
    final row = await _db
        .customSelect('SELECT value FROM sync_cursor')
        .getSingleOrNull();
    return row?.read<String>('value');
  }

  @override
  Future<void> setCursor(String cursor) => _db.customStatement(
    'INSERT OR REPLACE INTO sync_cursor (id, value) VALUES (1, ?)',
    [cursor],
  );

  @override
  Future<void> clear() async {
    await _db.customStatement('DELETE FROM sync_records');
    await _db.customStatement('DELETE FROM sync_files');
    await _db.customStatement('DELETE FROM sync_cursor');
  }

  @override
  Future<void> close() async {
    await _changes.close();
    await _db.close();
  }

  static Map<String, Object?> _decode(String data) =>
      jsonDecode(data) as Map<String, Object?>;
}

/// The tables are plain SQL, so the package needs no generated code.
class _SyncDatabase extends GeneratedDatabase {
  _SyncDatabase(super.executor);

  @override
  int get schemaVersion => 1;

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (_) async {
      await customStatement('''
CREATE TABLE sync_records (
  collection TEXT NOT NULL,
  id TEXT NOT NULL,
  is_pending INTEGER NOT NULL,
  is_conflicted INTEGER NOT NULL,
  data TEXT NOT NULL,
  PRIMARY KEY (collection, id)
) WITHOUT ROWID''');
      await customStatement(
        'CREATE INDEX sync_records_pending '
        'ON sync_records (is_pending) WHERE is_pending = 1',
      );
      await customStatement(
        'CREATE INDEX sync_records_conflicted '
        'ON sync_records (is_conflicted) WHERE is_conflicted = 1',
      );
      await customStatement(
        'CREATE TABLE sync_files (id TEXT NOT NULL PRIMARY KEY, '
        'data TEXT NOT NULL)',
      );
      await customStatement(
        'CREATE TABLE sync_cursor (id INTEGER NOT NULL PRIMARY KEY '
        'CHECK (id = 1), value TEXT NOT NULL)',
      );
    },
  );
}
