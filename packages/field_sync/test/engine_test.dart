import 'dart:async';
import 'dart:typed_data';

import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:test/test.dart';

import 'harness.dart';

void main() {
  late InMemorySyncServer server;
  late Device device;

  setUp(() async {
    server = InMemorySyncServer(pageSize: 2)
      ..edit('jobs', 'J1', {'title': 'Lift', 'status': 'todo'})
      ..edit('jobs', 'J2', {'title': 'Alarm', 'status': 'todo'})
      ..edit('customers', 'C1', {'name': 'Asha'});
    device = Device(server);
    await device.syncNow();
    device.spy.pushes.clear();
  });

  group('local edits', () {
    test('are visible at once and queued', () async {
      await device.jobs.update('J1', {'status': 'done'});
      expect((await device.read('J1'))!['status'], 'done');
      expect(await device.state('J1'), SyncState.pending);
      expect(server.read('jobs', 'J1')!['status'], 'todo');
    });

    test('reach the server and end up synced', () async {
      await device.jobs.update('J1', {'status': 'done'}, remove: ['title']);
      final report = await device.syncNow();
      expect(report.pushed, 1);
      expect(report.isComplete, isTrue);
      expect(server.read('jobs', 'J1'), {'status': 'done'});
      expect(await device.state('J1'), SyncState.synced);
      expect(await device.queue(), isEmpty);
    });

    test('to one record go out as one request', () async {
      for (var i = 0; i < 10; i++) {
        await device.jobs.update('J1', {'count': i});
      }
      await device.syncNow();
      expect(device.spy.pushes, hasLength(1));
      expect(server.read('jobs', 'J1')!['count'], 9);
    });

    test('that cancel out are not sent', () async {
      await device.jobs.update('J1', {'status': 'done'});
      await device.jobs.update('J1', {'status': 'todo'});
      expect(await device.state('J1'), SyncState.synced);
      await device.syncNow();
      expect(device.spy.pushes, isEmpty);
    });

    test('go out in the order the records were first changed', () async {
      final customers = device.sync.collection('customers');
      await customers.create({'name': 'Ravi'}, id: 'C9');
      await device.jobs.create({'customer': 'C9'}, id: 'A1');
      await customers.update('C9', {'name': 'Ravi K'});
      await device.syncNow();
      expect(device.spy.pushes.map((p) => p.ref.id), ['C9', 'A1']);
    });

    test('are copied, so changing the map later has no effect', () async {
      final tags = <Object?>['a'];
      await device.jobs.update('J1', {'tags': tags});
      tags.add('b');
      expect((await device.read('J1'))!['tags'], ['a']);
      expect(
        () async => (await device.read('J1'))!['x'] = 1,
        throwsUnsupportedError,
      );
    });

    test('that are not JSON are refused and change nothing', () async {
      await expectLater(
        device.jobs.update('J1', {'at': DateTime(2027)}),
        throwsArgumentError,
      );
      await expectLater(
        device.jobs.update('J1', {'n': double.nan}),
        throwsArgumentError,
      );
      expect(await device.state('J1'), SyncState.synced);
    });

    test('can store null, which is not the same as removing', () async {
      await device.jobs.update('J1', {'status': null});
      await device.syncNow();
      expect(server.read('jobs', 'J1'), {'title': 'Lift', 'status': null});
    });

    test('need a record that exists', () async {
      await expectLater(device.jobs.update('nope', {}), throwsStateError);
      await expectLater(device.jobs.create({}, id: 'J1'), throwsStateError);
      await device.jobs.delete('nope');
    });

    test('can be discarded', () async {
      await device.jobs.update('J1', {'status': 'done'});
      await device.jobs.discardChanges('J1');
      expect((await device.read('J1'))!['status'], 'todo');
      expect(await device.queue(), isEmpty);
    });
  });

  group('create and delete', () {
    test('a new record gets an id and is created on the server', () async {
      final id = await device.jobs.create({'title': 'New'});
      expect(id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-')));
      await device.syncNow();
      expect(server.read('jobs', id), {'title': 'New'});
    });

    test('a record without fields is created too', () async {
      await device.jobs.create({}, id: 'E');
      expect((await device.syncNow()).pushed, 1);
      expect(server.read('jobs', 'E'), isEmpty);
    });

    test('a delete reaches the server and leaves nothing behind', () async {
      await device.jobs.delete('J1');
      expect(await device.jobs.get('J1'), isNull);
      expect((await device.queue()).single.isDelete, isTrue);
      await device.syncNow();
      expect(server.read('jobs', 'J1'), isNull);
      expect(
        await device.store.getRecord(const RecordRef('jobs', 'J1')),
        isNull,
      );
    });

    test('a record that was never sent is just dropped', () async {
      await device.jobs.create({'a': 1}, id: 'X');
      await device.jobs.delete('X');
      await device.syncNow();
      expect(device.spy.pushes, isEmpty);
    });

    test('a record deleted on the server disappears here', () async {
      server.delete('jobs', 'J1');
      await device.syncNow();
      expect(await device.jobs.get('J1'), isNull);
      expect((await device.jobs.getAll()).map((r) => r.id), ['J2']);
    });

    test('a deleted id can be used again', () async {
      await device.jobs.delete('J1');
      await device.jobs.create({'title': 'Again'}, id: 'J1');
      await device.syncNow();
      expect(server.read('jobs', 'J1'), {'title': 'Again'});
    });
  });

  group('pull', () {
    test('fetches every page and every collection', () async {
      expect(await device.jobs.getAll(), hasLength(2));
      expect(await device.sync.collection('customers').getAll(), hasLength(1));
    });

    test('updates records without local edits', () async {
      server.edit('jobs', 'J1', {'status': 'on hold'});
      expect((await device.syncNow()).pulled, 1);
      expect((await device.read('J1'))!['status'], 'on hold');
      expect(await device.state('J1'), SyncState.synced);
    });

    test('a failure is in the report and the next pass goes on', () async {
      server.edit('jobs', 'J1', {'status': 'on hold'});
      device.spy.before = (r) async {
        if (r is String) throw StateError('HTTP 500');
      };
      expect('${(await device.syncNow()).pullError}', contains('HTTP 500'));
      device.spy.before = null;
      expect((await device.syncNow()).pulled, 1);
    });
  });

  group('merge', () {
    test('edits to different fields are combined', () async {
      await device.jobs.update('J1', {'status': 'done'});
      server.edit('jobs', 'J1', {'title': 'Lift A'});
      final report = await device.syncNow();
      expect(report.merged, 1);
      expect(report.conflicts, 0);
      const both = {'title': 'Lift A', 'status': 'done'};
      expect(server.read('jobs', 'J1'), both);
      expect(await device.read('J1'), both);
      expect(await device.state('J1'), SyncState.synced);
    });

    test('keeps edits made while a request is under way', () async {
      await device.jobs.update('J1', {'status': 'done'});
      device.spy.after = (_) async {
        device.spy.after = null;
        await device.jobs.update('J1', {'status': 'todo', 'note': 'Reopened'});
      };
      await device.syncNow();
      expect(server.read('jobs', 'J1'), {
        'title': 'Lift',
        'status': 'todo',
        'note': 'Reopened',
      });
      expect(await device.state('J1'), SyncState.synced);
    });

    test('takes values the server fills in', () async {
      final filling = _FillingTransport(server);
      final sync = FieldSync(store: InMemorySyncStore(), transport: filling);
      final jobs = sync.collection('jobs');
      await jobs.create({'title': 'New'}, id: 'N');
      await sync.syncNow();
      final record = (await jobs.get('N'))!;
      expect(record.fields, {'title': 'New', 'number': 42});
      expect(record.state, SyncState.synced);
      expect(filling.pushes, 1);
    });
  });

  group('conflicts', () {
    Future<RecordConflict> makeConflict() async {
      await device.jobs.update('J1', {'status': 'done', 'note': 'Mine'});
      server.edit('jobs', 'J1', {'status': 'on hold', 'title': 'Lift A'});
      expect((await device.syncNow()).conflicts, 1);
      return (await device.conflicts()).single;
    }

    test('show all three values and keep the local one visible', () async {
      final conflict = await makeConflict();
      final field = conflict.fields.single;
      expect(field.field, 'status');
      expect(field.base.value, 'todo');
      expect(field.local.value, 'done');
      expect(field.remote.value, 'on hold');
      final record = (await device.jobs.get('J1'))!;
      expect(record.state, SyncState.conflict);
      expect(record.conflict, isNotNull);
      expect(record.fields['status'], 'done');
    });

    test('hold back only their own record', () async {
      await makeConflict();
      device.spy.pushes.clear();
      await device.jobs.update('J1', {'note': 'More'});
      await device.jobs.update('J2', {'status': 'done'});
      await device.syncNow();
      expect(device.spy.pushes.map((p) => p.ref.id), ['J2']);
    });

    test('keepLocal sends the local value and merges the rest', () async {
      await device.sync.keepLocal(await makeConflict());
      await device.syncNow();
      expect(server.read('jobs', 'J1'), {
        'status': 'done',
        'note': 'Mine',
        'title': 'Lift A',
      });
      expect(await device.state('J1'), SyncState.synced);
    });

    test('keepRemote takes the server value and keeps other edits', () async {
      await device.sync.keepRemote(await makeConflict());
      await device.syncNow();
      expect(server.read('jobs', 'J1'), {
        'status': 'on hold',
        'note': 'Mine',
        'title': 'Lift A',
      });
    });

    test('resolve can use a new value', () async {
      await device.sync.resolve(await makeConflict(), {
        'status': const Choice.value('review'),
      });
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['status'], 'review');
    });

    test('resolve needs a choice for exactly the conflicting fields', () async {
      final conflict = await makeConflict();
      expect(() => device.sync.resolve(conflict, {}), throwsArgumentError);
      expect(
        () => device.sync.resolve(conflict, {
          'status': Choice.local,
          'title': Choice.local,
        }),
        throwsArgumentError,
      );
    });

    test('a decision on an outdated conflict is refused', () async {
      final conflict = await makeConflict();
      server.edit('jobs', 'J1', {'status': 'cancelled'});
      await device.syncNow();
      await expectLater(
        device.sync.keepLocal(conflict),
        throwsA(isA<StaleConflictException>()),
      );
      final current = (await device.conflicts()).single;
      expect(current.fields.single.remote.value, 'cancelled');

      await device.jobs.update('J1', {'status': 'todo'});
      await expectLater(
        device.sync.keepLocal(current),
        throwsA(isA<StaleConflictException>()),
      );
    });

    test('go away when an edit makes both sides agree', () async {
      await makeConflict();
      await device.jobs.update('J1', {'status': 'on hold'});
      expect(await device.conflicts(), isEmpty);
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['note'], 'Mine');
    });

    test('discarding local changes takes the server copy', () async {
      await makeConflict();
      await device.jobs.discardChanges('J1');
      expect(await device.read('J1'), server.read('jobs', 'J1'));
      expect(await device.state('J1'), SyncState.synced);
    });

    test('deleted there, edited here: keep mine', () async {
      await device.jobs.update('J1', {'status': 'done'});
      server.delete('jobs', 'J1');
      await device.syncNow();
      final conflict = (await device.conflicts()).single;
      expect(conflict.isDeleteConflict, isTrue);
      expect(conflict.remote, isNull);
      expect(() => device.sync.resolve(conflict, {}), throwsArgumentError);

      await device.sync.keepLocal(conflict);
      await device.syncNow();
      expect(server.read('jobs', 'J1'), {'title': 'Lift', 'status': 'done'});
    });

    test('deleted there, edited here: accept the delete', () async {
      await device.jobs.update('J1', {'status': 'done'});
      server.delete('jobs', 'J1');
      await device.syncNow();
      await device.sync.keepRemote((await device.conflicts()).single);
      expect(await device.jobs.get('J1'), isNull);
      expect(await device.queue(), isEmpty);
    });

    test('deleted here, edited there', () async {
      await device.jobs.delete('J1');
      await device.jobs.delete('J2');
      server
        ..edit('jobs', 'J1', {'status': 'done'})
        ..edit('jobs', 'J2', {'status': 'done'});
      await device.syncNow();
      final conflicts = await device.conflicts();
      expect(conflicts.map((c) => c.local), [null, null]);

      await device.sync.keepLocal(conflicts[0]);
      await device.sync.keepRemote(conflicts[1]);
      await device.syncNow();
      expect(server.read('jobs', 'J1'), isNull);
      expect(await device.read('J2'), {'title': 'Alarm', 'status': 'done'});
    });

    test('deleted on both sides is no conflict', () async {
      await device.jobs.delete('J1');
      server.delete('jobs', 'J1');
      await device.syncNow();
      expect(await device.conflicts(), isEmpty);
      expect(await device.queue(), isEmpty);
    });
  });

  group('failures', () {
    void serverErrors() => device.spy.before = (r) async {
      if (r is PushRequest) throw StateError('HTTP 503');
    };

    test('being offline never uses up attempts', () async {
      device.files['photo'] = Uint8List(3);
      await device.jobs.update('J1', {'status': 'done'});
      await device.jobs.update('J2', {'photo': 'photo'}, files: ['photo']);
      device.online = false;
      for (var i = 0; i < 50; i++) {
        expect((await device.syncNow()).unavailable, isNotNull);
        device.clock.advance(const Duration(minutes: 10));
      }
      expect((await device.queue()).map((i) => i.attempts), [0, 0, 0]);
      device.online = true;
      expect((await device.syncNow()).pushed, 2);
    });

    test('edits made offline go out as one request', () async {
      device.online = false;
      for (var i = 0; i < 3; i++) {
        await device.jobs.update('J1', {'count': i});
        await device.syncNow();
      }
      device.online = true;
      await device.syncNow();
      expect(device.spy.pushes, hasLength(1));
    });

    test('back off, give up, and go again on request', () async {
      serverErrors();
      await device.jobs.update('J1', {'status': 'done'});
      expect((await device.syncNow()).failed, 1);
      // Not due yet, not even after another edit.
      await device.jobs.update('J1', {'note': 'x'});
      expect((await device.syncNow()).failed, 0);

      for (var i = 0; i < 5; i++) {
        device.clock.advance(const Duration(minutes: 10));
        await device.syncNow();
      }
      final item = (await device.queue()).single;
      expect(item.attempts, 4);
      expect(item.hasFailed, isTrue);
      expect(item.lastError, contains('HTTP 503'));
      expect(await device.state('J1'), SyncState.failed);

      device.spy.before = null;
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['status'], 'todo');
      await device.sync.retryFailed();
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['status'], 'done');
      expect(server.read('jobs', 'J1')!['note'], 'x');
    });

    test('a refused change fails at once and a new edit retries', () async {
      final strict = InMemorySyncServer(
        validate: (r) =>
            r.patch?.set['status'] == 'bad' ? 'Unknown status' : null,
      );
      device = Device(strict);
      await device.jobs.create({'status': 'bad'}, id: 'J');
      await device.syncNow();
      final record = (await device.jobs.get('J'))!;
      expect(record.state, SyncState.failed);
      expect(record.lastError, 'Unknown status');

      await device.jobs.update('J', {'status': 'good'});
      await device.syncNow();
      expect(strict.read('jobs', 'J'), {'status': 'good'});
    });

    test('one bad record does not hold up the others', () async {
      device.spy.before = (r) async {
        if (r is PushRequest && r.ref.id == 'J1') throw StateError('HTTP 500');
      };
      await device.jobs.update('J1', {'status': 'done'});
      await device.jobs.update('J2', {'status': 'done'});
      final report = await device.syncNow();
      expect((report.pushed, report.failed), (1, 1));
    });

    test('a conflict without a newer version counts as a failure', () async {
      final broken = _ConflictTransport();
      final sync = FieldSync(store: InMemorySyncStore(), transport: broken);
      await sync.collection('jobs').create({'a': 1}, id: 'X');
      expect((await sync.syncNow()).failed, 1);
      expect(broken.pushes, 1);
    });
  });

  group('lost responses', () {
    /// The server saves the next change, but the answer never arrives.
    void loseNextResponse() => device.spy.after = (r) async {
      if (r is! PushRequest) return;
      device.spy.after = null;
      throw StateError('Connection lost');
    };

    test('do not apply a change twice', () async {
      loseNextResponse();
      await device.jobs.update('J1', {'status': 'done'});
      await device.syncNow();
      device.clock.advance(const Duration(minutes: 1));
      await device.syncNow();
      expect(
        device.spy.pushes.map((p) => p.idempotencyKey).toSet(),
        hasLength(1),
      );
      expect(server.records.firstWhere((r) => r.ref.id == 'J1').version, 2);
      expect(await device.state('J1'), SyncState.synced);
    });

    test('a repeated request is the same even after more edits', () async {
      loseNextResponse();
      await device.jobs.update('J1', {'status': 'done'});
      await device.syncNow();
      await device.jobs.update('J1', {'note': 'Later'});
      device.clock.advance(const Duration(minutes: 1));
      await device.syncNow();
      final [first, second, third] = device.spy.pushes;
      expect(second.toJson(), first.toJson());
      expect(third.patch!.set, {'note': 'Later'});
      expect(server.read('jobs', 'J1')!['note'], 'Later');
    });

    test('undoing an edit after a lost response still undoes it', () async {
      loseNextResponse();
      await device.jobs.update('J1', {'status': 'done'});
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['status'], 'done');

      // The device looks unchanged now, but the server is not.
      await device.jobs.update('J1', {'status': 'todo'});
      await device.syncNow();
      expect((await device.read('J1'))!['status'], 'todo');
      device.clock.advance(const Duration(minutes: 1));
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['status'], 'todo');
      expect(await device.state('J1'), SyncState.synced);
    });

    test('are still remembered after going offline', () async {
      device.spy.after = (_) async {
        device.spy.after = null;
        device.online = false;
        throw StateError('Connection lost');
      };
      await device.jobs.update('J1', {'status': 'done'});
      await device.syncNow();
      device.clock.advance(const Duration(minutes: 1));
      expect((await device.syncNow()).unavailable, isNotNull);
      await device.jobs.update('J1', {'status': 'todo'});
      device.online = true;
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['status'], 'todo');
    });

    test('deleting a new record after a lost response deletes it', () async {
      loseNextResponse();
      await device.jobs.create({'a': 1}, id: 'N');
      await device.syncNow();
      await device.jobs.delete('N');
      device.clock.advance(const Duration(minutes: 1));
      await device.syncNow();
      expect(server.read('jobs', 'N'), isNull);
      expect(await device.queue(), isEmpty);
    });

    test('a newer server copy waits for the answer, then merges', () async {
      loseNextResponse();
      await device.jobs.update('J1', {'status': 'done'});
      await device.syncNow();
      server.edit('jobs', 'J1', {'title': 'Lift A'});
      await device.syncNow();
      expect(await device.conflicts(), isEmpty);
      device.clock.advance(const Duration(minutes: 1));
      await device.syncNow();
      expect(await device.read('J1'), {'title': 'Lift A', 'status': 'done'});
      expect(await device.state('J1'), SyncState.synced);
    });
  });

  group('files', () {
    test('reach the server before the record that needs them', () async {
      device.files['p1'] = Uint8List.fromList([1, 2, 3]);
      await device.jobs.update('J1', {'photo': 'p1'}, files: ['p1']);
      device.spy.before = (r) async {
        if (r is PushRequest) expect(server.files, contains('p1'));
      };
      final report = await device.syncNow();
      expect((report.uploaded, report.pushed), (1, 1));
      expect(server.files['p1'], [1, 2, 3]);
      expect(await device.queue(), isEmpty);
    });

    test('hold back their record until they are uploaded', () async {
      await device.jobs.update('J1', {'photo': 'p1'}, files: ['p1']);
      await device.jobs.update('J2', {'status': 'done'});
      final report = await device.syncNow();
      expect((report.failed, report.pushed), (1, 1));
      expect(server.read('jobs', 'J1'), isNot(contains('photo')));

      device.files['p1'] = Uint8List(1);
      device.clock.advance(const Duration(minutes: 1));
      await device.syncNow();
      expect(server.read('jobs', 'J1')!['photo'], 'p1');
    });

    test('can be cancelled', () async {
      await device.jobs.update('J1', {'photo': 'p1'}, files: ['p1']);
      await device.syncNow();
      await device.jobs.update('J1', {}, remove: ['photo']);
      await device.sync.cancelFile('p1');
      expect(await device.queue(), isEmpty);
    });

    test('are dropped with their record', () async {
      await device.jobs.create({'photo': 'p1'}, id: 'N', files: ['p1']);
      await device.jobs.delete('N');
      expect(await device.queue(), isEmpty);
    });
  });

  test('calls to syncNow share one pass', () async {
    await device.jobs.update('J1', {'status': 'done'});
    final [a, b] = await Future.wait([device.syncNow(), device.syncNow()]);
    expect(identical(a, b), isTrue);
  });

  test('clearing during a pass leaves nothing behind', () async {
    await device.jobs.update('J1', {'status': 'done'});
    device.spy.after = (_) async {
      device.spy.after = null;
      await device.sync.clear();
    };
    await device.syncNow();
    expect(await device.jobs.getAll(), isEmpty);
    expect(await device.queue(), isEmpty);
    await device.syncNow();
    expect(await device.jobs.getAll(), hasLength(2));
  });

  test('events tell what happened', () async {
    final events = <SyncEvent>[];
    device.sync.events.listen(events.add);
    await device.jobs.update('J1', {'status': 'done'});
    await device.jobs.update('J2', {'status': 'done'});
    server.edit('jobs', 'J2', {'status': 'on hold'});
    await device.syncNow();
    await pumpEventQueue();
    expect(events, [
      isA<ChangePushed>(),
      isA<ConflictFound>().having((e) => e.ref.id, 'id', 'J2'),
    ]);
  });
}

class _FillingTransport implements SyncTransport {
  _FillingTransport(this.server);
  final InMemorySyncServer server;
  int pushes = 0;

  @override
  Future<PushResult> push(PushRequest request) async {
    pushes++;
    server.push(request);
    // The server adds a field in the same step.
    final record = server.records.firstWhere((r) => r.ref == request.ref);
    return PushAccepted(
      SyncRecord(
        ref: record.ref,
        version: record.version,
        fields: {...record.fields, 'number': 42},
      ),
    );
  }

  @override
  Future<PullPage> pull(String? cursor) async =>
      const PullPage(records: [], cursor: '0');

  @override
  Future<void> uploadFile(String fileId, Uint8List bytes) async {}
}

class _ConflictTransport implements SyncTransport {
  int pushes = 0;

  @override
  Future<PushResult> push(PushRequest request) async {
    pushes++;
    return PushConflict(
      SyncRecord(ref: request.ref, version: 0, fields: const {}),
    );
  }

  @override
  Future<PullPage> pull(String? cursor) async =>
      const PullPage(records: [], cursor: '0');

  @override
  Future<void> uploadFile(String fileId, Uint8List bytes) async {}
}
