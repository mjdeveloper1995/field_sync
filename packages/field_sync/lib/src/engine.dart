// Not exported, so its members don't need documentation comments.
// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'backoff.dart';
import 'conflict.dart';
import 'events.dart';
import 'json.dart';
import 'merge.dart';
import 'protocol.dart';
import 'store.dart';
import 'stored.dart';

/// Reads the bytes of a file the app queued for upload.
typedef FileReader = Future<Uint8List> Function(String fileId);

/// Moves data between a store and a server. Internal: apps use `FieldSync`.
///
/// Every step can be interrupted at any point. A request is saved before it
/// is sent and stays saved until its answer has been taken in.
class SyncEngine {
  SyncEngine({
    required this.store,
    required this.transport,
    required this.readFile,
    required this.backoff,
    required this.clock,
  });

  final SyncStore store;
  final SyncTransport transport;
  final FileReader? readFile;
  final Backoff backoff;
  final DateTime Function() clock;

  final _events = StreamController<SyncEvent>.broadcast();
  final _random = Random.secure();
  int _lastOrder = 0;

  /// Goes up when the store is cleared, so that answers to older requests
  /// are not written into the empty store.
  int _generation = 0;
  Future<SyncReport>? _running;

  Stream<SyncEvent> get events => _events.stream;

  Future<void> close() => _events.close();

  /// Completes when no pass is running.
  Future<void> settled() async {
    try {
      await _running;
    } catch (_) {
      // Whoever started the pass gets the error.
    }
  }

  // ------------------------------------------------------------ local edits

  /// Changes the local copy of a record and queues the result.
  ///
  /// [change] gets the current local fields, or `null` if there are none, and
  /// returns the new ones, or `null` to delete.
  Future<void> edit(
    RecordRef ref,
    Fields? Function(Fields? current) change, {
    Iterable<String> files = const [],
  }) => store.transaction(() async {
    final row =
        await store.getRecord(ref) ??
        StoredRecord(ref: ref, version: 0, base: null, local: null);
    final next = change(row.local);
    final local = next == null ? null : freezeFields(next);
    for (final id in files) {
      await store.putFile(
        StoredFile(
          id: id,
          ref: ref,
          order: _nextOrder(),
          nextAttemptAt: clock(),
        ),
      );
    }
    await _save(_settle(_withLocal(row, local)).row);
  });

  /// Drops local changes that haven't been sent.
  Future<void> discard(RecordRef ref) => store.transaction(() async {
    final row = await store.getRecord(ref);
    if (row == null) return;
    await _removeFilesOf(ref);
    await _save(_settle(_withLocal(row, row.base)).row);
  });

  /// Applies a decision on [conflict].
  ///
  /// [decide] gets the merged fields, with local values where the sides
  /// disagree, or `null` if one side deleted the record.
  Future<void> resolve(
    RecordConflict conflict,
    Fields? Function(Fields? merged) decide,
  ) => store.transaction(() async {
    final row = await store.getRecord(conflict.ref);
    final remote = row?.remote;
    if (row == null ||
        remote == null ||
        !row.isConflicted ||
        remote.version != conflict.remoteVersion ||
        !jsonEquals(row.local, conflict.local)) {
      throw StaleConflictException(conflict.ref);
    }
    final mine = row.local;
    final local = decide(
      mine == null || remote.deleted
          ? null
          : threeWayMerge(
              base: row.base ?? const {},
              local: mine,
              remote: remote.fields,
            ).merged,
    );
    await _save(
      _withLocal(
        _takeBase(row, remote),
        local == null ? null : freezeFields(local),
      ),
    );
  });

  /// Queues everything the engine had given up on.
  Future<void> retryFailed() => store.transaction(() async {
    for (final row in await store.getPendingRecords()) {
      final pending = row.pending!;
      if (pending.failed) {
        await store.putRecord(_copy(row, pending: _restart(pending)));
      }
    }
    for (final file in await store.getFiles()) {
      if (!file.failed) continue;
      await store.putFile(
        StoredFile(
          id: file.id,
          ref: file.ref,
          order: file.order,
          nextAttemptAt: clock(),
        ),
      );
    }
  });

  Future<void> clear() => store.transaction(() async {
    await store.clear();
    _generation++;
  });

  // -------------------------------------------------------------- sync pass

  /// Runs a pass, or joins the one that is already running.
  Future<SyncReport> run() =>
      _running ??= _run().whenComplete(() => _running = null);

  Future<SyncReport> _run() async {
    final tally = _Tally(_generation);
    try {
      await _uploadFiles(tally);
      await _pushAll(tally);
      await _pullAll(tally);
    } on SyncUnavailableException catch (e) {
      tally.unavailable = e;
    }
    return tally.report();
  }

  /// When there is something to do next, or `null` if there is nothing.
  Future<DateTime?> nextDueAt() async {
    DateTime? next;
    void consider(DateTime at) {
      if (next == null || at.isBefore(next!)) next = at;
    }

    final blocked = <RecordRef>{};
    for (final file in await store.getFiles()) {
      blocked.add(file.ref);
      if (!file.failed) consider(file.nextAttemptAt);
    }
    for (final row in await store.getPendingRecords()) {
      final pending = row.pending!;
      if (pending.failed || row.isConflicted) continue;
      if (pending.request == null && blocked.contains(row.ref)) continue;
      consider(pending.nextAttemptAt);
    }
    return next;
  }

  bool _isDue(DateTime at) => !at.isAfter(clock());

  // ---------------------------------------------------------------- uploads

  Future<void> _uploadFiles(_Tally tally) async {
    final files = await store.getFiles()
      ..sort((a, b) => a.order.compareTo(b.order));
    for (final file in files) {
      if (file.failed || !_isDue(file.nextAttemptAt)) continue;
      if (tally.generation != _generation) return;
      Object? error;
      try {
        final read = readFile;
        if (read == null) {
          throw StateError('Pass readFile to FieldSync to upload files');
        }
        await transport.uploadFile(file.id, await read(file.id));
      } on SyncUnavailableException {
        rethrow;
      } catch (e) {
        error = e;
      }

      final gaveUp = await store.transaction(() async {
        if (tally.generation != _generation) return false;
        final current = (await store.getFiles())
            .where((f) => f.id == file.id && f.order == file.order)
            .firstOrNull;
        // Removed, or queued again with new contents, in the meantime.
        if (current == null) return false;
        if (error == null) {
          await store.removeFile(file.id);
          return false;
        }
        final attempts = current.attempts + 1;
        final failed =
            error is SyncRejectedException || attempts >= backoff.maxAttempts;
        await store.putFile(
          StoredFile(
            id: current.id,
            ref: current.ref,
            order: current.order,
            attempts: attempts,
            nextAttemptAt: clock().add(backoff.delay(attempts)),
            failed: failed,
            lastError: '$error',
          ),
        );
        return failed;
      });
      if (error == null) {
        tally.uploaded++;
        _emit(FileUploaded(file.ref, file.id));
      } else {
        tally.failed++;
        _emit(
          AttemptFailed(
            file.ref,
            fileId: file.id,
            error: error,
            attempts: file.attempts + 1,
            gaveUp: gaveUp,
          ),
        );
      }
    }
  }

  // ------------------------------------------------------------------- push

  Future<void> _pushAll(_Tally tally) async {
    final rows = await store.getPendingRecords()
      ..sort((a, b) => a.pending!.order.compareTo(b.pending!.order));
    for (final row in rows) {
      // Merging after a conflict, or an edit made while a request was under
      // way, leaves more to send. The limit is there so that one busy record
      // can't hold up the rest.
      for (var i = 0; i < 5; i++) {
        if (!await _pushOne(row.ref, tally)) break;
      }
    }
  }

  /// Sends one request for [ref]. Returns whether there may be more to send.
  Future<bool> _pushOne(RecordRef ref, _Tally tally) async {
    final prepared = await _prepare(ref, tally.generation);
    if (prepared == null) return false;
    final (:request, :isNew) = prepared;

    final PushResult result;
    try {
      result = await transport.push(request);
      final record = result.record;
      if (record.ref != ref) {
        throw FormatException('The server answered for ${record.ref}');
      }
      if (result is PushConflict && record.version <= request.baseVersion) {
        throw FormatException(
          'The server reported a conflict on $ref but has no newer version',
        );
      }
    } on SyncUnavailableException {
      // It never got there, so later edits can still join this change. An
      // older request may have arrived the first time and has to stay.
      if (isNew) await _forget(ref, request, tally.generation);
      rethrow;
    } catch (error) {
      await _pushFailed(ref, request, error, tally);
      return false;
    }

    final events = <SyncEvent>[];
    await store.transaction(() async {
      final row = await _awaiting(ref, request, tally.generation);
      if (row == null) return;
      final next = switch (result) {
        PushAccepted(:final record) => _accept(row, request, record),
        PushConflict(:final record) => _copy(
          row,
          remote: _newer(row.remote, record),
          pending: _restart(row.pending!, keepRequest: false),
        ),
      };
      if (result is PushAccepted) {
        tally.pushed++;
        events.add(ChangePushed(ref));
      }
      await _settleAndSave(next, tally, events);
    });
    events.forEach(_emit);
    return true;
  }

  /// Decides what to send for [ref] and saves it before it goes out.
  Future<({PushRequest request, bool isNew})?> _prepare(
    RecordRef ref,
    int generation,
  ) => store.transaction(() async {
    if (generation != _generation) return null;
    final row = await store.getRecord(ref);
    final pending = row?.pending;
    if (row == null ||
        pending == null ||
        pending.failed ||
        row.isConflicted ||
        !_isDue(pending.nextAttemptAt)) {
      return null;
    }
    if (pending.request case final request?) {
      return (request: request, isNew: false);
    }
    if (!row.isDirty) {
      await _save(_copy(row, pending: null));
      return null;
    }
    // Never point the server at a file it doesn't have.
    if ((await store.getFiles()).any((f) => f.ref == ref)) return null;

    final local = row.local;
    final key = newId();
    final request = local == null
        ? PushRequest.delete(
            ref: ref,
            baseVersion: row.version,
            idempotencyKey: key,
          )
        : PushRequest(
            ref: ref,
            baseVersion: row.version,
            idempotencyKey: key,
            patch: FieldPatch.between(row.base ?? const {}, local),
          );
    await store.putRecord(
      _copy(row, pending: _copyPending(pending, request: request)),
    );
    return (request: request, isNew: true);
  });

  /// The stored record, if it still waits for the answer to [request].
  Future<StoredRecord?> _awaiting(
    RecordRef ref,
    PushRequest request,
    int generation,
  ) async {
    if (generation != _generation) return null;
    final row = await store.getRecord(ref);
    final key = row?.pending?.request?.idempotencyKey;
    return key == request.idempotencyKey ? row : null;
  }

  Future<void> _forget(RecordRef ref, PushRequest request, int generation) =>
      store.transaction(() async {
        final row = await _awaiting(ref, request, generation);
        if (row == null) return;
        final next = _copy(
          row,
          pending: _copyPending(row.pending!, request: null),
        );
        await _save(_settle(_queueIfDirty(next)).row);
      });

  Future<void> _pushFailed(
    RecordRef ref,
    PushRequest request,
    Object error,
    _Tally tally,
  ) async {
    final event = await store.transaction(() async {
      final row = await _awaiting(ref, request, tally.generation);
      if (row == null) return null;
      final attempts = row.pending!.attempts + 1;
      final rejected = error is SyncRejectedException;
      final failed = rejected || attempts >= backoff.maxAttempts;
      final next = _copy(
        row,
        pending: PendingPush(
          order: row.pending!.order,
          attempts: attempts,
          nextAttemptAt: clock().add(backoff.delay(attempts)),
          failed: failed,
          lastError: '$error',
          // A refusal is an answer. After anything else the server may have
          // saved the change, so the same request goes out again.
          request: rejected ? null : request,
        ),
      );
      await _save(_settle(_queueIfDirty(next)).row);
      return AttemptFailed(
        ref,
        error: error,
        attempts: attempts,
        gaveUp: failed,
      );
    });
    if (event == null) return;
    tally.failed++;
    _emit(event);
  }

  /// Takes in the answer to a change the server saved.
  StoredRecord _accept(
    StoredRecord row,
    PushRequest request,
    SyncRecord record,
  ) {
    // What this device had when it sent the request.
    final sent = request.patch?.applyTo(row.base ?? const {});
    final local = row.local;
    final next = _takeBase(row, record);
    if (local == null || sent == null || record.deleted) {
      return _withLocal(next, local, keepRequest: false);
    }
    // Keep edits made since then, and take values the server filled in.
    final merged = threeWayMerge(
      base: sent,
      local: local,
      remote: record.fields,
    ).merged;
    return _withLocal(next, merged, keepRequest: false);
  }

  // ------------------------------------------------------------------- pull

  Future<void> _pullAll(_Tally tally) async {
    while (tally.generation == _generation) {
      final cursor = await store.getCursor();
      final PullPage page;
      try {
        page = await transport.pull(cursor);
        if (page.hasMore && page.cursor == cursor) {
          throw const FormatException(
            'The server has more changes but returned the same cursor',
          );
        }
      } on SyncUnavailableException {
        rethrow;
      } catch (e) {
        tally.pullError = e;
        return;
      }

      final events = <SyncEvent>[];
      final stop = await store.transaction(() async {
        if (tally.generation != _generation) return true;
        for (final record in page.records) {
          await _takeIn(record, tally, events);
        }
        await store.setCursor(page.cursor);
        return !page.hasMore;
      });
      events.forEach(_emit);
      if (stop) return;
    }
  }

  Future<void> _takeIn(
    SyncRecord record,
    _Tally tally,
    List<SyncEvent> events,
  ) async {
    final row = await store.getRecord(record.ref);
    if (row == null) {
      if (record.deleted) return;
      await store.putRecord(
        StoredRecord(
          ref: record.ref,
          version: record.version,
          base: record.fields,
          local: record.fields,
        ),
      );
      tally.pulled++;
      events.add(ChangePulled(record.ref));
      return;
    }
    if (record.version <= row.version ||
        record.version <= (row.remote?.version ?? 0)) {
      return;
    }
    await _settleAndSave(_copy(row, remote: record), tally, events);
  }

  // ------------------------------------------------------------------ state

  /// Merges [StoredRecord.remote] into the local copy if that is possible
  /// without a decision.
  ({StoredRecord row, _Settled outcome}) _settle(StoredRecord row) {
    final remote = row.remote;
    if (remote == null) return (row: row, outcome: _Settled.nothing);
    if (remote.version <= row.version) {
      return (row: _copy(row, remote: null), outcome: _Settled.nothing);
    }
    // The open request was made on the current base. Its answer comes first.
    if (row.pending?.request != null) {
      return (row: row, outcome: _Settled.nothing);
    }

    final next = _takeBase(row, remote);
    final theirs = next.base;
    final mine = row.local;
    if (!row.isDirty || jsonEquals(mine, theirs)) {
      return (row: _withLocal(next, theirs), outcome: _Settled.pulled);
    }
    if (jsonEquals(row.base, theirs)) {
      return (row: _withLocal(next, mine), outcome: _Settled.pulled);
    }
    if (mine == null || theirs == null) {
      return (row: row, outcome: _Settled.conflict);
    }
    final merge = threeWayMerge(
      base: row.base ?? const {},
      local: mine,
      remote: theirs,
    );
    if (merge.hasConflicts) return (row: row, outcome: _Settled.conflict);
    return (row: _withLocal(next, merge.merged), outcome: _Settled.merged);
  }

  Future<void> _settleAndSave(
    StoredRecord row,
    _Tally tally,
    List<SyncEvent> events,
  ) async {
    final (row: next, :outcome) = _settle(row);
    switch (outcome) {
      case _Settled.nothing:
        break;
      case _Settled.pulled:
        tally.pulled++;
        events.add(ChangePulled(row.ref));
      case _Settled.merged:
        tally.merged++;
        events.add(ChangesMerged(row.ref));
      case _Settled.conflict:
        tally.conflicts++;
        events.add(ConflictFound(row.ref));
    }
    await _save(next);
  }

  /// Makes [record] the copy that local changes are compared with.
  StoredRecord _takeBase(StoredRecord row, SyncRecord record) => StoredRecord(
    ref: row.ref,
    version: record.version,
    base: record.deleted ? null : record.fields,
    local: row.local,
    remote: (row.remote?.version ?? 0) > record.version ? row.remote : null,
    pending: row.pending,
  );

  /// Sets the local copy and queues or unqueues the record to match.
  StoredRecord _withLocal(
    StoredRecord row,
    Fields? local, {
    bool keepRequest = true,
  }) {
    final pending = row.pending;
    // A new situation deserves a new try, but an edit must not cut short a
    // wait after a failure, or typing would hammer a struggling server.
    final restart =
        pending != null &&
        (pending.failed || !keepRequest || pending.attempts == 0);
    return _queueIfDirty(
      StoredRecord(
        ref: row.ref,
        version: row.version,
        base: row.base,
        local: local,
        remote: row.remote,
        pending: restart
            ? _restart(pending, keepRequest: keepRequest)
            : pending,
      ),
    );
  }

  StoredRecord _queueIfDirty(StoredRecord row) {
    if (row.pending?.request != null) return row;
    if (!row.isDirty) return _copy(row, pending: null);
    if (row.pending != null) return row;
    return _copy(
      row,
      pending: PendingPush(order: _nextOrder(), nextAttemptAt: clock()),
    );
  }

  PendingPush _restart(PendingPush pending, {bool keepRequest = true}) =>
      PendingPush(
        order: pending.order,
        nextAttemptAt: clock(),
        request: keepRequest ? pending.request : null,
      );

  Future<void> _save(StoredRecord row) async {
    final gone =
        row.local == null &&
        row.base == null &&
        row.pending == null &&
        row.remote == null;
    // A deleted record doesn't need its files any more.
    if (row.local == null) await _removeFilesOf(row.ref);
    await (gone ? store.removeRecord(row.ref) : store.putRecord(row));
  }

  Future<void> _removeFilesOf(RecordRef ref) async {
    for (final file in await store.getFiles()) {
      if (file.ref == ref) await store.removeFile(file.id);
    }
  }

  static SyncRecord _newer(SyncRecord? a, SyncRecord b) =>
      a != null && a.version > b.version ? a : b;

  /// Creation time in microseconds, but always higher than the last one.
  int _nextOrder() =>
      _lastOrder = max(clock().millisecondsSinceEpoch * 1000, _lastOrder + 1);

  /// A random UUID (version 4).
  String newId() {
    final bytes = List.generate(16, (_) => _random.nextInt(256));
    bytes[6] = bytes[6] & 0x0f | 0x40;
    bytes[8] = bytes[8] & 0x3f | 0x80;
    final hex = [
      for (final b in bytes) b.toRadixString(16).padLeft(2, '0'),
    ].join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  void _emit(SyncEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}

enum _Settled { nothing, pulled, merged, conflict }

const _keep = Object();

StoredRecord _copy(
  StoredRecord row, {
  Object? remote = _keep,
  Object? pending = _keep,
}) => StoredRecord(
  ref: row.ref,
  version: row.version,
  base: row.base,
  local: row.local,
  remote: identical(remote, _keep) ? row.remote : remote as SyncRecord?,
  pending: identical(pending, _keep) ? row.pending : pending as PendingPush?,
);

PendingPush _copyPending(
  PendingPush pending, {
  required PushRequest? request,
}) => PendingPush(
  order: pending.order,
  nextAttemptAt: pending.nextAttemptAt,
  attempts: pending.attempts,
  failed: pending.failed,
  lastError: pending.lastError,
  request: request,
);

class _Tally {
  _Tally(this.generation);

  /// The [SyncEngine._generation] this pass belongs to.
  final int generation;
  int uploaded = 0;
  int pushed = 0;
  int pulled = 0;
  int merged = 0;
  int conflicts = 0;
  int failed = 0;
  SyncUnavailableException? unavailable;
  Object? pullError;

  SyncReport report() => SyncReport(
    uploaded: uploaded,
    pushed: pushed,
    pulled: pulled,
    merged: merged,
    conflicts: conflicts,
    failed: failed,
    unavailable: unavailable,
    pullError: pullError,
  );
}
