import '../merge.dart';
import '../protocol.dart';
import '../store.dart';
import '../stored.dart';

/// Checks that a [SyncStore] behaves as the engine expects.
///
/// Each check needs a new, empty store and throws if something is wrong:
///
/// ```dart
/// for (final MapEntry(key: name, value: check) in storeChecks.entries) {
///   test(name, () async {
///     final store = MyStore();
///     addTearDown(store.close);
///     await check(store);
///   });
/// }
/// ```
final Map<String, Future<void> Function(SyncStore store)> storeChecks =
    Map.unmodifiable({
      'saves and reads every part of a record': _roundTrip,
      'returns null and empty lists when nothing is there': _empty,
      'replaces a record with the same ref': _replace,
      'keeps collections apart': _collections,
      'finds pending and conflicted records': _queries,
      'removes records': _remove,
      'saves, replaces and removes files': _files,
      'saves the cursor': _cursor,
      'undoes a transaction that throws': _rollback,
      'joins nested transactions': _nested,
      'runs transactions one at a time': _serial,
      'reports changes after a transaction': _changes,
      'clears everything': _clear,
    });

final _time = DateTime.utc(2027, 1, 3, 9, 30, 15, 123);
const _ref = RecordRef('jobs', 'J1');

StoredRecord _record(
  RecordRef ref, {
  bool pending = false,
  SyncRecord? remote,
}) => StoredRecord(
  ref: ref,
  version: 3,
  base: const {'title': 'Lift', 'note': null},
  local: const {
    'title': 'Lift ⚙️ "A"',
    'tags': [
      1,
      2.5,
      {'x': true},
    ],
  },
  remote: remote,
  pending: pending
      ? PendingPush(order: 1767432615123001, nextAttemptAt: _time)
      : null,
);

final _full = StoredRecord(
  ref: _ref,
  version: 3,
  base: const {'title': 'Lift', 'note': null},
  local: null,
  remote: const SyncRecord.deleted(ref: _ref, version: 4),
  pending: PendingPush(
    order: 1767432615123001,
    nextAttemptAt: _time,
    attempts: 2,
    failed: true,
    lastError: 'HTTP 500',
    request: const PushRequest(
      ref: _ref,
      baseVersion: 3,
      idempotencyKey: 'key',
      patch: FieldPatch(set: {'title': 'Lift'}, unset: {'note'}),
    ),
  ),
);

StoredFile _file(String id, {int attempts = 0}) => StoredFile(
  id: id,
  ref: _ref,
  order: 1767432615123002,
  nextAttemptAt: _time,
  attempts: attempts,
  lastError: 'HTTP 500',
);

void _expect(Object? actual, Object? expected, String what) {
  if ('$actual' != '$expected') {
    throw StateError('$what: expected $expected, but got $actual');
  }
}

Object? _json(StoredRecord? record) => record?.toJson();

List<String> _ids(List<StoredRecord> records) =>
    [for (final r in records) '${r.ref}']..sort();

Future<void> _roundTrip(SyncStore store) async {
  const other = RecordRef('jobs', 'J2');
  await store.transaction(() async {
    await store.putRecord(_full);
    await store.putRecord(_record(other));
  });
  _expect(_json(await store.getRecord(_ref)), _json(_full), 'record');
  _expect(
    _json(await store.getRecord(other)),
    _json(_record(other)),
    'record without extras',
  );
}

Future<void> _empty(SyncStore store) async {
  _expect(await store.getRecord(_ref), null, 'getRecord');
  _expect(await store.getRecords('jobs'), <Object>[], 'getRecords');
  _expect(await store.getPendingRecords(), <Object>[], 'getPendingRecords');
  _expect(
    await store.getConflictedRecords(),
    <Object>[],
    'getConflictedRecords',
  );
  _expect(await store.getFiles(), <Object>[], 'getFiles');
  _expect(await store.getCursor(), null, 'getCursor');
}

Future<void> _replace(SyncStore store) async {
  await store.transaction(() => store.putRecord(_record(_ref, pending: true)));
  await store.transaction(() => store.putRecord(_record(_ref)));
  _expect(
    _json(await store.getRecord(_ref)),
    _json(_record(_ref)),
    'replaced record',
  );
  _expect((await store.getRecords('jobs')).length, 1, 'number of records');
  _expect(await store.getPendingRecords(), <Object>[], 'pending records');
}

Future<void> _collections(SyncStore store) async {
  await store.transaction(() async {
    await store.putRecord(_record(const RecordRef('jobs', 'same')));
    await store.putRecord(_record(const RecordRef('customers', 'same')));
    await store.putRecord(_record(const RecordRef('jobs', 'other')));
  });
  _expect(_ids(await store.getRecords('jobs')), [
    'jobs/other',
    'jobs/same',
  ], 'jobs');
  _expect(_ids(await store.getRecords('customers')), [
    'customers/same',
  ], 'customers');
}

Future<void> _queries(SyncStore store) async {
  RecordRef ref(String id) => RecordRef('jobs', id);
  SyncRecord remote(String id) =>
      SyncRecord(ref: ref(id), version: 4, fields: const {'title': 'Theirs'});
  await store.transaction(() async {
    await store.putRecord(_record(ref('clean')));
    await store.putRecord(_record(ref('pending'), pending: true));
    await store.putRecord(
      _record(ref('conflict'), pending: true, remote: remote('conflict')),
    );
    // Has a newer server copy, but the open request comes first.
    await store.putRecord(_full);
  });
  _expect(_ids(await store.getPendingRecords()), [
    'jobs/J1',
    'jobs/conflict',
    'jobs/pending',
  ], 'pending records');
  _expect(_ids(await store.getConflictedRecords()), [
    'jobs/conflict',
  ], 'conflicted records');
}

Future<void> _remove(SyncStore store) async {
  await store.transaction(() => store.putRecord(_full));
  await store.transaction(() async {
    await store.removeRecord(_ref);
    await store.removeRecord(const RecordRef('jobs', 'missing'));
  });
  _expect(await store.getRecord(_ref), null, 'removed record');
}

Future<void> _files(SyncStore store) async {
  await store.transaction(() async {
    await store.putFile(_file('a'));
    await store.putFile(_file('b'));
    await store.putFile(_file('a', attempts: 2));
  });
  final files = await store.getFiles()
    ..sort((a, b) => a.id.compareTo(b.id));
  _expect(
    [for (final f in files) f.toJson()],
    [_file('a', attempts: 2).toJson(), _file('b').toJson()],
    'files',
  );
  await store.transaction(() async {
    await store.removeFile('a');
    await store.removeFile('missing');
  });
  _expect([for (final f in await store.getFiles()) f.id], ['b'], 'files left');
}

Future<void> _cursor(SyncStore store) async {
  await store.transaction(() => store.setCursor('a'));
  await store.transaction(() => store.setCursor('b"\n'));
  _expect(await store.getCursor(), 'b"\n', 'cursor');
}

Future<void> _rollback(SyncStore store) async {
  await store.transaction(() async {
    await store.putRecord(_record(_ref));
    await store.setCursor('before');
  });
  var passedOn = false;
  try {
    await store.transaction(() async {
      await store.putRecord(_full);
      await store.putRecord(_record(const RecordRef('jobs', 'J2')));
      await store.putFile(_file('a'));
      await store.setCursor('after');
      throw const FormatException('stop');
    });
  } on FormatException {
    passedOn = true;
  }
  _expect(passedOn, true, 'error passed on');
  _expect(
    _json(await store.getRecord(_ref)),
    _json(_record(_ref)),
    'record after rollback',
  );
  _expect((await store.getRecords('jobs')).length, 1, 'number of records');
  _expect(await store.getFiles(), <Object>[], 'files after rollback');
  _expect(await store.getCursor(), 'before', 'cursor after rollback');

  await store.transaction(() => store.setCursor('next'));
  _expect(await store.getCursor(), 'next', 'cursor after a new transaction');
}

Future<void> _nested(SyncStore store) async {
  try {
    await store.transaction(() async {
      await store.transaction(() => store.putRecord(_full));
      _expect(
        _json(await store.getRecord(_ref)),
        _json(_full),
        'write of the inner transaction',
      );
      throw const FormatException('stop');
    });
  } on FormatException {
    // Expected.
  }
  _expect(
    await store.getRecord(_ref),
    null,
    'inner write after the outer transaction failed',
  );
}

Future<void> _serial(SyncStore store) async {
  await store.transaction(() => store.setCursor('0'));
  await Future.wait([
    for (var i = 0; i < 20; i++)
      store.transaction(() async {
        final count = int.parse((await store.getCursor())!);
        await Future<void>.delayed(Duration.zero);
        await store.setCursor('${count + 1}');
      }),
  ]);
  _expect(await store.getCursor(), '20', 'counter');
}

Future<void> _changes(SyncStore store) async {
  Future<String?> cursorAtNextChange() =>
      store.changes.first.then((_) => store.getCursor());
  final first = cursorAtNextChange();
  final second = cursorAtNextChange();
  await store.transaction(() => store.setCursor('a'));
  const wait = Duration(seconds: 5);
  _expect(await first.timeout(wait), 'a', 'cursor seen by a listener');
  _expect(await second.timeout(wait), 'a', 'cursor seen by another listener');
}

Future<void> _clear(SyncStore store) async {
  await store.transaction(() async {
    await store.putRecord(_full);
    await store.putFile(_file('a'));
    await store.setCursor('a');
  });
  await store.transaction(store.clear);
  await _empty(store);
}
