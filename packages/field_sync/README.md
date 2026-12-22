# field_sync

An offline-first sync engine for Dart and Flutter. Your app reads and writes on the device and never waits for the network. Changes are sent when they can be, combined with other people's changes field by field, and **when two people change the same field, a person decides**.

It works with your own server, any database and any state management. The core is pure Dart and has no dependencies.

> This is an early release. The API may change before 1.0.

## Before you start

Your server has to follow a small [contract](https://github.com/mjdeveloper1995/field_sync/blob/main/packages/field_sync/doc/server_contract.md): records have versions, changes can be fetched after a cursor, and a repeated request is not applied twice. An existing REST API usually needs changes for this.

## Install

```sh
dart pub add field_sync field_sync_drift
```

[`field_sync_drift`](https://pub.dev/packages/field_sync_drift) saves the data in SQLite. You can also write your own [`SyncStore`](#your-own-store).

## Use

```dart
final sync = FieldSync(
  store: DriftSyncStore(driftDatabase(name: 'sync')),
  transport: MyTransport(), // talks to your server
);
sync.start(); // syncs in the background while the app runs

final jobs = sync.collection('jobs');

// Saved on the device at once, with or without a network.
final id = await jobs.create({'title': 'Lift service', 'status': 'todo'});
await jobs.update(id, {'status': 'done'});
await jobs.delete(id);

// Emits now and after every change, local or from the server.
jobs.watchAll().listen((records) {
  for (final job in records) {
    print('${job.fields['title']}: ${job.state.name}');
    // synced, pending, conflict or failed
  }
});
```

Field values are plain JSON. Store dates as strings, for example.

### Connect your server

Implement three methods. [`http_transport.dart`](https://github.com/mjdeveloper1995/field_sync/blob/main/packages/field_sync/example/http_transport.dart) is a complete one you can copy.

```dart
class MyTransport implements SyncTransport {
  Future<PushResult> push(PushRequest request) async { ... }
  Future<PullPage> pull(String? cursor) async { ... }
  Future<void> uploadFile(String fileId, Uint8List bytes) async { ... }
}
```

What you throw decides what happens next:

| Throw | When | What the engine does |
| --- | --- | --- |
| `SyncUnavailableException` | The request did not reach the server: no network, or signed out | Keeps the change. Never counts as a failed attempt |
| `SyncRejectedException` | The server refused the change, such as a 422 | Marks it as failed at once |
| Anything else | A timeout or a server error | Tries again later, and gives up after 8 attempts |

To send changes as soon as the network is back, pass a stream to `start`. With [`connectivity_plus`](https://pub.dev/packages/connectivity_plus):

```dart
sync.start(
  online: Connectivity().onConnectivityChanged.map(
    (results) => !results.contains(ConnectivityResult.none),
  ),
);
```

## Conflicts

Say the last synced copy of a job was `{title: Lift, status: todo}`.

| Field | On this device | On the server | Result |
| --- | --- | --- | --- |
| `title` | Lift | Lift A | Lift A, merged |
| `note` | Belt replaced | | Belt replaced, merged |
| `status` | done | on hold | Conflict |

Only this record waits for a decision. Everything else keeps syncing. The app goes on showing the local value, and you get all three values to build a screen with:

```dart
sync.watchConflicts().listen((conflicts) async {
  for (final conflict in conflicts) {
    for (final field in conflict.fields) {
      print('${field.field}: ${field.local} here, ${field.remote} there');
    }
  }
});

await sync.resolve(conflict, {
  'status': Choice.local, // or Choice.remote, or Choice.value('review')
});
```

`keepLocal(conflict)` and `keepRemote(conflict)` settle all fields at once. They also settle the case where one side deleted the record and the other side changed it (`conflict.isDeleteConflict`).

If the record changes while someone is looking at the screen, `resolve` throws a `StaleConflictException` and doesn't apply a decision made on old values.

## Files

Name the files a record needs, and they are uploaded before the record is sent. The server never gets a record that points to a missing photo.

```dart
final sync = FieldSync(
  store: store,
  transport: transport,
  readFile: (fileId) => File('$folder/$fileId').readAsBytes(),
);

await jobs.update(id, {'photo': 'p1.jpg'}, files: ['p1.jpg']);
```

## Failures

`watchQueue()` lists everything that waits, with the number of attempts and the last error. `retryFailed()` tries again after the engine has given up, and `discardChanges(id)` goes back to the server's copy. Failed changes are never dropped on their own.

Call `clear()` when a user signs out. It also deletes changes that were never sent.

## Test your app

`package:field_sync/testing.dart` has a server that runs in memory and a network that misbehaves on request:

```dart
final server = InMemorySyncServer();
final network = SimulatedNetwork(server.transport);
final sync = FieldSync(store: InMemorySyncStore(), transport: network);

network.condition = NetworkCondition.flaky;
```

A flaky network also loses *responses*: the server has saved the change, but the app never hears about it. This is where duplicates come from, and it is hard to test by hand.

The package tests itself the same way. Three users make random edits on a bad network, and the test checks that all devices end up the same, that nobody's edit is lost, and that nobody overwrites a value they haven't seen.

## Your own store

Implement `SyncStore` to use another database, and run the included checks on it:

```dart
import 'package:field_sync/testing.dart';

void main() {
  for (final MapEntry(key: name, value: check) in storeChecks.entries) {
    test(name, () => check(MyStore()));
  }
}
```

## Limits

- Fields are the unit of merging. A list or a nested map is one value, so two people who add to the same list get a conflict.
- Changes go out in the order the records were first edited, but one that fails doesn't stop the ones after it. A server that checks references may refuse a record whose parent failed.
- Syncing runs while the app runs. For syncing with the app closed, call `syncNow()` from a package such as `workmanager`, and make sure the app isn't using the same store at the same time.
- `watchAll()` reads the whole collection after each change. This suits thousands of records, not hundreds of thousands.
- The data on the device is not encrypted.

## A full app

[FieldLog](https://github.com/mjdeveloper1995/flutter-offline-field-app) is an open-source Flutter app for field inspections. This package started as its sync engine.

## Author

Built by **[Mayur Jain](https://github.com/mjdeveloper1995)**, a mobile developer with 10+ years in Android and Flutter.

[Website](https://mayur-bio.web.app) · [LinkedIn](https://www.linkedin.com/in/mayurjain-mobile) · [GitHub](https://github.com/mjdeveloper1995)
