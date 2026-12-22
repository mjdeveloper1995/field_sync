import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:test/test.dart';

import 'harness.dart';

void main() {
  late InMemorySyncServer server;

  setUp(() {
    server = InMemorySyncServer()..edit('jobs', 'J1', {'status': 'todo'});
  });

  /// Runs [body] with a device whose clock follows the fake time.
  void run(
    void Function(FakeAsync async, Device device, StreamController<bool> online)
    body,
  ) => fakeAsync((async) {
    final clock = TestClock();
    final device = Device(server, clock: clock);
    final online = StreamController<bool>();
    Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => clock.advance(const Duration(milliseconds: 100)),
    );
    body(async, device, online);
    unawaited(device.sync.dispose());
    unawaited(online.close());
    async.elapse(const Duration(seconds: 1));
  });

  test('syncs on start, after an edit and on every poll', () {
    run((async, device, online) {
      device.sync.start(online: online.stream);
      async.elapse(const Duration(milliseconds: 100));
      expect(device.spy.pulls, 1);

      unawaited(device.jobs.update('J1', {'status': 'done'}));
      async.elapse(const Duration(milliseconds: 500));
      expect(device.spy.pushes, isEmpty, reason: 'waits for more edits');
      async.elapse(const Duration(seconds: 1));
      expect(server.read('jobs', 'J1')!['status'], 'done');

      server.edit('jobs', 'J1', {'status': 'on hold'});
      async.elapse(const Duration(seconds: 30));
      Fields? fields;
      unawaited(device.read('J1').then((f) => fields = f));
      async.flushMicrotasks();
      expect(fields!['status'], 'on hold');
    });
  });

  test('does not spin offline and sends as soon as it is online', () {
    run((async, device, online) {
      device.online = false;
      device.sync.start(online: online.stream, pollInterval: null);
      unawaited(device.jobs.create({'a': 1}, id: 'N'));
      final states = <SyncStatus>[];
      device.sync.statusChanges.listen(states.add);
      async.elapse(const Duration(minutes: 5));
      expect(states.where((s) => s.isSyncing).length, lessThan(5));

      device.online = true;
      online.add(true);
      async.elapse(const Duration(milliseconds: 100));
      expect(server.read('jobs', 'N'), {'a': 1});
      expect(device.sync.status.lastCompletedAt, isNotNull);
    });
  });

  test('retries on its own after a failure', () {
    run((async, device, online) {
      device.sync.start(pollInterval: null);
      async.elapse(const Duration(seconds: 1));
      device.spy.before = (r) async {
        if (r is! PushRequest) return;
        device.spy.before = null;
        throw StateError('HTTP 500');
      };
      unawaited(device.jobs.update('J1', {'status': 'done'}));
      async.elapse(const Duration(seconds: 5));
      expect(server.read('jobs', 'J1')!['status'], 'done');
    });
  });

  test('an edit made during a pass is sent afterwards', () {
    run((async, device, online) {
      device.sync.start(pollInterval: null);
      async.elapse(const Duration(seconds: 1));
      // The pass is already past the push step here.
      device.spy.before = (r) async {
        if (r is! String) return;
        device.spy.before = null;
        await device.jobs.update('J1', {'status': 'done'});
      };
      unawaited(device.syncNow());
      async.elapse(const Duration(seconds: 2));
      expect(server.read('jobs', 'J1')!['status'], 'done');
    });
  });

  test('is quiet while a conflict or a failed file waits', () {
    run((async, device, online) {
      unawaited(device.syncNow());
      async.elapse(const Duration(milliseconds: 100));
      unawaited(device.jobs.update('J1', {'status': 'done'}));
      server.edit('jobs', 'J1', {'status': 'on hold'});
      unawaited(device.jobs.create({'p': 'x'}, id: 'N', files: ['x']));
      device.sync.start(pollInterval: null);
      async.elapse(const Duration(hours: 1));
      final pulls = device.spy.pulls;
      expect(pulls, lessThan(12));
      async.elapse(const Duration(hours: 1));
      expect(device.spy.pulls, pulls);
    });
  });

  test('stops, and streams end on dispose', () {
    run((async, device, online) {
      device.sync.start();
      async.elapse(const Duration(seconds: 1));
      device.sync.stop();
      final pulls = device.spy.pulls;
      async.elapse(const Duration(minutes: 5));
      expect(device.spy.pulls, pulls);
      var done = false;
      device.sync.events.listen(null, onDone: () => done = true);
      unawaited(device.sync.dispose());
      async.flushMicrotasks();
      expect(done, isTrue);
      expect(device.syncNow, throwsStateError);
    });
  });

  test('watchAll emits now and after each change', () async {
    final device = Device(server);
    final seen = <List<Object?>>[];
    final sub = device.jobs.watchAll().listen(
      (all) => seen.add([for (final r in all) r.fields['status']]),
    );
    await pumpEventQueue();
    await device.syncNow();
    await device.jobs.update('J1', {'status': 'done'});
    await pumpEventQueue();
    expect(seen.first, isEmpty);
    expect(seen.last, ['done']);
    await sub.cancel();
  });
}
