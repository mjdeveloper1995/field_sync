// ignore_for_file: avoid_print
import 'dart:io';

import 'package:drift/native.dart';
import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:field_sync_drift/field_sync_drift.dart';

/// Saves an edit offline, closes everything, and sends it after a restart.
Future<void> main() async {
  final folder = Directory.systemTemp.createTempSync('field_sync');
  final file = File('${folder.path}/sync.sqlite');
  final server = InMemorySyncServer();
  final network = SimulatedNetwork(
    server.transport,
    condition: NetworkCondition.offline,
  );

  FieldSync open() => FieldSync(
    // In a Flutter app: DriftSyncStore(driftDatabase(name: 'sync'))
    store: DriftSyncStore(NativeDatabase(file)),
    transport: network,
  );

  var sync = open();
  await sync.collection('jobs').create({'title': 'Lift service'}, id: 'J1');
  await sync.syncNow();
  await sync.dispose();
  await sync.store.close();
  print('Closed while offline. Server: ${server.read('jobs', 'J1')}');

  network.condition = NetworkCondition.online;
  sync = open();
  await sync.syncNow();
  print('Opened again online.  Server: ${server.read('jobs', 'J1')}');
  await sync.dispose();
  await sync.store.close();
  folder.deleteSync(recursive: true);
}
