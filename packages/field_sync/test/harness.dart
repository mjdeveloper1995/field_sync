import 'dart:math';
import 'dart:typed_data';

import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';

class TestClock {
  DateTime now = DateTime.utc(2027, 1, 3, 9);
  DateTime call() => now;
  void advance(Duration by) => now = now.add(by);
}

/// Passes requests on, unless [fail] throws, and remembers the pushes.
class SpyTransport implements SyncTransport {
  SpyTransport(this.inner);

  final SyncTransport inner;
  final pushes = <PushRequest>[];
  int uploads = 0;
  int pulls = 0;

  /// Runs before a request is passed on.
  Future<void> Function(Object request)? before;

  /// Runs after the server answered, before the app gets the answer.
  Future<void> Function(Object request)? after;

  Future<T> _send<T>(Object request, Future<T> Function() send) async {
    await before?.call(request);
    final result = await send();
    await after?.call(request);
    return result;
  }

  @override
  Future<PushResult> push(PushRequest request) {
    pushes.add(request);
    return _send(request, () => inner.push(request));
  }

  @override
  Future<PullPage> pull(String? cursor) {
    pulls++;
    return _send(cursor ?? '', () => inner.pull(cursor));
  }

  @override
  Future<void> uploadFile(String fileId, Uint8List bytes) {
    uploads++;
    return _send(bytes, () => inner.uploadFile(fileId, bytes));
  }
}

/// One device connected to a server.
class Device {
  Device(InMemorySyncServer server, {TestClock? clock, int maxAttempts = 4})
    : clock = clock ?? TestClock() {
    spy = SpyTransport(server.transport);
    network = SimulatedNetwork(spy, random: Random(1));
    sync = FieldSync(
      store: store,
      transport: network,
      clock: this.clock.call,
      readFile: (id) async => files[id] ?? (throw StateError('No file $id')),
      backoff: Backoff(maxAttempts: maxAttempts, random: Random(1)),
    );
  }

  final TestClock clock;
  final store = InMemorySyncStore();
  final files = <String, Uint8List>{};
  late final SpyTransport spy;
  late final SimulatedNetwork network;
  late final FieldSync sync;

  SyncCollection get jobs => sync.collection('jobs');

  set online(bool value) => network.condition = value
      ? NetworkCondition.online
      : NetworkCondition.offline;

  Future<SyncReport> syncNow() => sync.syncNow();

  Future<Fields?> read(String id) async => (await jobs.get(id))?.fields;

  Future<SyncState?> state(String id) async => (await jobs.get(id))?.state;

  Future<List<RecordConflict>> conflicts() => sync.watchConflicts().first;

  Future<List<QueueItem>> queue() => sync.watchQueue().first;
}
