import 'dart:io';
import 'dart:math';

import 'package:drift/native.dart';
import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:field_sync_drift/field_sync_drift.dart';
import 'package:test/test.dart';

void main() {
  for (final MapEntry(key: name, value: check) in storeChecks.entries) {
    test('DriftSyncStore $name', () async {
      final store = DriftSyncStore(NativeDatabase.memory());
      addTearDown(store.close);
      await check(store);
    });
  }

  group('on disk', () {
    late Directory folder;
    late File file;
    setUp(() {
      folder = Directory.systemTemp.createTempSync('field_sync');
      file = File('${folder.path}/sync.sqlite');
    });
    tearDown(() => folder.deleteSync(recursive: true));

    test('unsent edits, conflicts and the cursor survive a restart', () async {
      final server = InMemorySyncServer()
        ..edit('jobs', 'J1', {'status': 'todo'})
        ..edit('jobs', 'J2', {'status': 'todo'});
      final network = SimulatedNetwork(server.transport);

      FieldSync open() => FieldSync(
        store: DriftSyncStore(NativeDatabase(file)),
        transport: network,
      );
      Future<void> close(FieldSync sync) async {
        await sync.dispose();
        await sync.store.close();
      }

      var sync = open();
      await sync.syncNow();
      await sync.collection('jobs').update('J1', {'status': 'done'});
      server.edit('jobs', 'J1', {'status': 'on hold'});
      await sync.syncNow();
      network.condition = NetworkCondition.offline;
      await sync.collection('jobs').update('J2', {'status': 'done'});
      await sync.syncNow();
      await close(sync);

      sync = open();
      final jobs = sync.collection('jobs');
      expect((await jobs.get('J1'))!.state, SyncState.conflict);
      expect((await jobs.get('J2'))!.state, SyncState.pending);

      network.condition = NetworkCondition.online;
      await sync.keepLocal((await sync.watchConflicts().first).single);
      final report = await sync.syncNow();
      expect((report.pushed, report.pulled), (2, 0));
      expect(server.read('jobs', 'J1'), {'status': 'done'});
      expect(server.read('jobs', 'J2'), {'status': 'done'});
      await close(sync);
    });

    test('a restart in the middle of a request sends it only once', () async {
      final server = InMemorySyncServer();
      final network = SimulatedNetwork(
        server.transport,
        condition: NetworkCondition.flaky,
        failureRate: 1,
        // The first failure loses the response, not the request.
        random: _LoseResponse(),
      );
      var sync = FieldSync(
        store: DriftSyncStore(NativeDatabase(file)),
        transport: network,
      );
      await sync.collection('jobs').create({'n': 1}, id: 'J');
      await sync.syncNow();
      expect(server.read('jobs', 'J'), {'n': 1});
      await sync.dispose();
      await sync.store.close();

      network.condition = NetworkCondition.online;
      sync = FieldSync(
        store: DriftSyncStore(NativeDatabase(file)),
        transport: network,
        clock: () => DateTime.now().add(const Duration(minutes: 1)),
      );
      await sync.syncNow();
      expect(server.records.single.version, 1);
      expect((await sync.collection('jobs').get('J'))!.state, SyncState.synced);
      await sync.dispose();
      await sync.store.close();
    });
  });
}

class _LoseResponse implements Random {
  @override
  bool nextBool() => false;
  @override
  double nextDouble() => 0;
  @override
  int nextInt(int max) => 0;
}
