// ignore_for_file: avoid_print
import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';

/// Two people edit the same job, one of them without a network.
///
/// The server runs in memory here. In an app, write a [SyncTransport] for
/// your own server and use a store that saves to disk, such as the one in
/// `field_sync_drift`.
Future<void> main() async {
  final server = InMemorySyncServer()
    ..edit('jobs', 'J1', {'title': 'Lift service', 'status': 'todo'});
  final network = SimulatedNetwork(server.transport);

  final sync = FieldSync(store: InMemorySyncStore(), transport: network);
  final jobs = sync.collection('jobs');
  await sync.syncNow();

  // The network goes away. Edits still work.
  network.condition = NetworkCondition.offline;
  await jobs.update('J1', {'status': 'done', 'note': 'Belt replaced'});
  await sync.syncNow();
  print('Offline:  ${await jobs.get('J1')}');

  // Meanwhile the office changes the title and the status.
  server.edit('jobs', 'J1', {'title': 'Lift A service', 'status': 'on hold'});

  // Back online. The title and the note merge. The status needs a decision.
  network.condition = NetworkCondition.online;
  await sync.syncNow();
  final conflict = (await sync.watchConflicts().first).single;
  for (final field in conflict.fields) {
    print(
      'Conflict: ${field.field} is ${field.local} here, '
      '${field.remote} on the server',
    );
  }

  await sync.resolve(conflict, {'status': Choice.local});
  await sync.syncNow();
  print('Device:   ${await jobs.get('J1')}');
  print('Server:   ${server.read('jobs', 'J1')}');

  await sync.dispose();
  await sync.store.close();
}
