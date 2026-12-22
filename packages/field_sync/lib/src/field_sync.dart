import 'dart:async';

import 'backoff.dart';
import 'conflict.dart';
import 'engine.dart';
import 'events.dart';
import 'json.dart';
import 'protocol.dart';
import 'store.dart';
import 'stored.dart';

/// Where a record stands compared with the server.
enum SyncState {
  /// The server has everything.
  synced,

  /// Changes wait to be sent.
  pending,

  /// Someone has to choose between this device's copy and the server's.
  conflict,

  /// Sending failed too often or was refused. Waits for
  /// [FieldSync.retryFailed] or a new edit.
  failed,
}

/// A record as the app sees it.
class SyncedRecord {
  SyncedRecord._(StoredRecord row)
    : ref = row.ref,
      fields = row.local!,
      version = row.version,
      state = _stateOf(row),
      lastError = row.pending?.lastError,
      conflict = conflictOf(row);

  static SyncState _stateOf(StoredRecord row) {
    if (row.isConflicted) return SyncState.conflict;
    return switch (row.pending) {
      null => SyncState.synced,
      PendingPush(failed: true) => SyncState.failed,
      _ => SyncState.pending,
    };
  }

  /// Which record this is.
  final RecordRef ref;

  /// The id.
  String get id => ref.id;

  /// The fields, including changes that haven't been sent. Unmodifiable.
  final Fields fields;

  /// The server version this copy is based on, or 0 if it was never synced.
  final int version;

  /// Where the record stands.
  final SyncState state;

  /// Why the last attempt to send it failed.
  final String? lastError;

  /// The conflict, when [state] is [SyncState.conflict].
  final RecordConflict? conflict;

  @override
  String toString() => 'SyncedRecord($ref ${state.name} $fields)';
}

/// A change or a file waiting to be sent.
class QueueItem {
  const QueueItem._({
    required this.ref,
    required this.attempts,
    required this.nextAttemptAt,
    required this.hasFailed,
    required this.lastError,
    this.fileId,
    this.isDelete = false,
  });

  /// The record.
  final RecordRef ref;

  /// The file, or `null` if this is a change to the record itself.
  final String? fileId;

  /// Whether the change deletes the record.
  final bool isDelete;

  /// How often sending has failed.
  final int attempts;

  /// Not sent before this time.
  final DateTime nextAttemptAt;

  /// Whether the engine gave up until [FieldSync.retryFailed].
  final bool hasFailed;

  /// Why the last attempt failed.
  final String? lastError;
}

/// What [FieldSync] is doing.
class SyncStatus {
  const SyncStatus._({
    this.isSyncing = false,
    this.lastCompletedAt,
    this.lastReport,
  });

  /// Whether a pass is running.
  final bool isSyncing;

  /// When a pass last ran to the end without a problem.
  final DateTime? lastCompletedAt;

  /// What the last pass did.
  final SyncReport? lastReport;
}

/// Keeps records on this device and on a server in step.
///
/// Reads and writes go to [store] and never wait for the network. Call
/// [start] to sync in the background, or [syncNow] to do it by hand.
class FieldSync {
  /// Creates a client.
  ///
  /// [readFile] is needed only if records are saved with `files`. [clock] is
  /// for tests.
  FieldSync({
    required this.store,
    required SyncTransport transport,
    FileReader? readFile,
    Backoff? backoff,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _engine = SyncEngine(
      store: store,
      transport: transport,
      readFile: readFile,
      backoff: backoff ?? Backoff(),
      clock: _clock,
    );
  }

  /// Where the data is kept. Close it yourself after [dispose].
  final SyncStore store;

  final DateTime Function() _clock;
  late final SyncEngine _engine;
  final _statusChanges = StreamController<SyncStatus>.broadcast();
  SyncStatus _status = const SyncStatus._();

  StreamSubscription<void>? _storeChanges;
  StreamSubscription<bool>? _onlineChanges;
  Timer? _poll;
  Timer? _wake;
  Duration _editDelay = Duration.zero;
  bool _started = false;
  bool _disposed = false;

  /// The records in the collection called [name]. Collections don't need to
  /// be declared.
  SyncCollection collection(String name) => SyncCollection._(this, name);

  // ------------------------------------------------------------------- sync

  /// Syncs in the background until [stop].
  ///
  /// A pass runs now, [editDelay] after a local change, when a retry is due,
  /// every [pollInterval] (unless it is `null`), and when [online] emits
  /// `true`. Connect [online] to a package such as `connectivity_plus` so
  /// that changes go out as soon as the network is back.
  void start({
    Stream<bool>? online,
    Duration editDelay = const Duration(milliseconds: 800),
    Duration? pollInterval = const Duration(seconds: 30),
  }) {
    if (_disposed) throw StateError('FieldSync was disposed');
    if (_started) return;
    _started = true;
    _editDelay = editDelay;
    _storeChanges = store.changes.listen((_) {
      // While a pass runs, most changes are its own. It looks for what is
      // left when it ends.
      if (!_status.isSyncing) unawaited(_schedule());
    });
    _onlineChanges = online?.listen((isOnline) {
      if (isOnline) _syncInBackground();
    });
    if (pollInterval != null) {
      _poll = Timer.periodic(pollInterval, (_) => _syncInBackground());
    }
    _syncInBackground();
  }

  /// Stops syncing in the background. A pass that is running finishes.
  void stop() {
    _started = false;
    unawaited(_storeChanges?.cancel());
    unawaited(_onlineChanges?.cancel());
    _storeChanges = null;
    _onlineChanges = null;
    _poll?.cancel();
    _wake?.cancel();
  }

  /// Uploads files, sends local changes and fetches the server's changes.
  ///
  /// Problems with the network or the server are in the report and don't
  /// throw. If a pass is running already, this waits for that one.
  ///
  /// A change that failed a moment ago is left out until its
  /// [QueueItem.nextAttemptAt].
  Future<SyncReport> syncNow() async {
    if (_disposed) throw StateError('FieldSync was disposed');
    _wake?.cancel();
    _setStatus(isSyncing: true);
    SyncReport? report;
    try {
      report = await _engine.run();
      return report;
    } finally {
      _setStatus(isSyncing: false, report: report);
      // Without a connection everything stays due. Waking up for it would
      // spin, so wait for the next edit, poll or network change instead.
      if (report != null && report.unavailable == null) {
        await _schedule();
      }
    }
  }

  void _syncInBackground() {
    // An error from the store has nobody to catch it here. The next pass
    // reports it again to whoever calls syncNow.
    if (!_disposed) syncNow().ignore();
  }

  /// Sets the timer for the next thing that is due.
  Future<void> _schedule() async {
    if (!_started) return;
    final next = await _engine.nextDueAt();
    if (!_started) return;
    _wake?.cancel();
    if (next == null) return;
    final wait = next.difference(_clock());
    _wake = Timer(wait > _editDelay ? wait : _editDelay, _syncInBackground);
  }

  void _setStatus({required bool isSyncing, SyncReport? report}) {
    _status = SyncStatus._(
      isSyncing: isSyncing,
      lastCompletedAt: report != null && report.isComplete
          ? _clock()
          : _status.lastCompletedAt,
      lastReport: report ?? _status.lastReport,
    );
    if (!_disposed) _statusChanges.add(_status);
  }

  /// What is going on right now.
  SyncStatus get status => _status;

  /// Emits when [status] changes.
  Stream<SyncStatus> get statusChanges => _statusChanges.stream;

  /// What the engine did, one event at a time. Useful for a log.
  Stream<SyncEvent> get events => _engine.events;

  // ------------------------------------------------------------------ queue

  /// Emits everything that waits to be sent, in order, now and after every
  /// change.
  Stream<List<QueueItem>> watchQueue() => _watch(() async {
    final items = <(int, QueueItem)>[
      for (final file in await store.getFiles())
        (
          file.order,
          QueueItem._(
            ref: file.ref,
            fileId: file.id,
            attempts: file.attempts,
            nextAttemptAt: file.nextAttemptAt,
            hasFailed: file.failed,
            lastError: file.lastError,
          ),
        ),
      for (final row in await store.getPendingRecords())
        (
          row.pending!.order,
          QueueItem._(
            ref: row.ref,
            isDelete: row.local == null,
            attempts: row.pending!.attempts,
            nextAttemptAt: row.pending!.nextAttemptAt,
            hasFailed: row.pending!.failed,
            lastError: row.pending!.lastError,
          ),
        ),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    return [for (final (_, item) in items) item];
  });

  /// Puts everything that failed back in the queue.
  Future<void> retryFailed() => _engine.retryFailed();

  /// Stops waiting for a file, for example because the user removed it. Take
  /// it out of the record's fields as well.
  Future<void> cancelFile(String fileId) =>
      store.transaction(() => store.removeFile(fileId));

  // -------------------------------------------------------------- conflicts

  /// Emits every open conflict, now and after every change.
  Stream<List<RecordConflict>> watchConflicts() => _watch(
    () async =>
        [for (final row in await store.getConflictedRecords()) conflictOf(row)!]
          ..sort((a, b) => a.ref.toString().compareTo(b.ref.toString())),
  );

  /// Settles [conflict] field by field.
  ///
  /// [choices] needs an entry for every field in [RecordConflict.fields].
  /// For a delete conflict use [keepLocal] or [keepRemote].
  ///
  /// Throws a [StaleConflictException] if the record changed since the
  /// conflict was read.
  Future<void> resolve(RecordConflict conflict, Map<String, Choice> choices) {
    if (conflict.isDeleteConflict) {
      throw ArgumentError.value(
        conflict,
        'conflict',
        'One side deleted the record. Use keepLocal or keepRemote',
      );
    }
    final names = {for (final f in conflict.fields) f.field};
    final missing = names.difference(choices.keys.toSet());
    final unknown = choices.keys.toSet().difference(names);
    if (missing.isNotEmpty || unknown.isNotEmpty) {
      throw ArgumentError.value(
        choices,
        'choices',
        'Needs one choice for each of $names',
      );
    }
    return _engine.resolve(conflict, (merged) {
      final fields = {...merged!};
      for (final c in conflict.fields) {
        final value = choices[c.field]!.pick(c);
        if (value.isPresent) {
          fields[c.field] = value.value;
        } else {
          fields.remove(c.field);
        }
      }
      return fields;
    });
  }

  /// Settles [conflict] with this device's values, and keeps what the server
  /// changed in other fields.
  ///
  /// In a delete conflict this keeps the whole local side: the record comes
  /// back on the server, or is deleted there.
  Future<void> keepLocal(RecordConflict conflict) => conflict.isDeleteConflict
      ? _engine.resolve(conflict, (_) => conflict.local)
      : resolve(conflict, {
          for (final f in conflict.fields) f.field: Choice.local,
        });

  /// Settles [conflict] with the server's values, and keeps what this device
  /// changed in other fields.
  ///
  /// In a delete conflict this takes the whole server side.
  Future<void> keepRemote(RecordConflict conflict) => conflict.isDeleteConflict
      ? _engine.resolve(conflict, (_) => conflict.remote)
      : resolve(conflict, {
          for (final f in conflict.fields) f.field: Choice.remote,
        });

  // ---------------------------------------------------------------- cleanup

  /// Deletes everything on this device, including changes that were never
  /// sent. For signing out.
  Future<void> clear() => _engine.clear();

  /// Stops for good. Streams end and the client can't be used any more.
  Future<void> dispose() async {
    if (_disposed) return;
    stop();
    _disposed = true;
    await _engine.settled();
    await _engine.close();
    await _statusChanges.close();
  }

  /// Runs [query] now and after every change in the store.
  Stream<T> _watch<T>(Future<T> Function() query) {
    late final StreamController<T> controller;
    StreamSubscription<void>? changes;
    var running = false;
    var again = false;

    Future<void> refresh() async {
      if (running) {
        again = true;
        return;
      }
      running = true;
      do {
        again = false;
        try {
          final value = await query();
          if (controller.hasListener) controller.add(value);
        } catch (e, s) {
          if (controller.hasListener) controller.addError(e, s);
        }
      } while (again && controller.hasListener);
      running = false;
    }

    controller = StreamController<T>(
      onListen: () {
        changes = store.changes.listen(
          (_) => refresh(),
          onDone: controller.close,
        );
        unawaited(refresh());
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }
}

/// The records of one kind, such as jobs or customers.
class SyncCollection {
  SyncCollection._(this._sync, this.name);

  final FieldSync _sync;

  /// The name of the collection.
  final String name;

  RecordRef _ref(String id) => RecordRef(name, id);

  /// Reads one record, or `null` if it doesn't exist or was deleted.
  Future<SyncedRecord?> get(String id) async {
    final row = await _sync.store.getRecord(_ref(id));
    return row?.local == null ? null : SyncedRecord._(row!);
  }

  /// Reads all records, sorted by id.
  Future<List<SyncedRecord>> getAll() async => [
    for (final row in await _sync.store.getRecords(name))
      if (row.local != null) SyncedRecord._(row),
  ]..sort((a, b) => a.id.compareTo(b.id));

  /// Emits one record now and after every change.
  Stream<SyncedRecord?> watch(String id) => _sync._watch(() => get(id));

  /// Emits all records, sorted by id, now and after every change.
  Stream<List<SyncedRecord>> watchAll() => _sync._watch(getAll);

  /// Adds a record and returns its id, a new UUID unless you pass one.
  ///
  /// [files] are ids of files the server must have before it gets this
  /// record. They are uploaded with the `readFile` given to [FieldSync].
  Future<String> create(
    Map<String, Object?> fields, {
    String? id,
    Iterable<String> files = const [],
  }) async {
    final newId = id ?? _sync._engine.newId();
    await _sync._engine.edit(_ref(newId), (current) {
      if (current != null) {
        throw StateError('$name/$newId exists already');
      }
      return fields;
    }, files: files);
    return newId;
  }

  /// Changes some fields and leaves the others alone.
  ///
  /// Setting a field to `null` stores a `null`. To remove fields, name them
  /// in [remove]. See [create] for [files].
  Future<void> update(
    String id,
    Map<String, Object?> changes, {
    Iterable<String> remove = const [],
    Iterable<String> files = const [],
  }) => _sync._engine.edit(_ref(id), (current) {
    if (current == null) throw StateError('$name/$id does not exist');
    return {...current, ...changes}..removeWhere((k, _) => remove.contains(k));
  }, files: files);

  /// Deletes a record. Does nothing if it doesn't exist.
  Future<void> delete(String id) => _sync._engine.edit(_ref(id), (_) => null);

  /// Drops the changes to a record that the server doesn't have yet.
  ///
  /// A change that was already sent and has no answer may still arrive. It
  /// is then undone with another change.
  Future<void> discardChanges(String id) => _sync._engine.discard(_ref(id));
}
