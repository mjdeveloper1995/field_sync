import 'dart:math';
import 'dart:typed_data';

import 'package:field_sync/field_sync.dart';
import 'package:field_sync/src/json.dart' show jsonEquals;
import 'package:field_sync/testing.dart';
import 'package:test/test.dart';

import 'harness.dart';

/// Several users make random edits on a bad network. Whatever happens:
///
/// 1. In the end every device has exactly what the server has.
/// 2. Every value someone typed has reached the server, unless they replaced
///    it, deleted the record or decided against it.
/// 3. Nobody overwrites or deletes a value on the server that they had not
///    seen, or been asked about, when they made their change.
/// 4. A value that its user replaced doesn't come back on its own.
/// 5. The server never has a record that points at a missing file.
void main() {
  test('random edits on a bad network', () async {
    const runs = 300;
    for (var seed = 0; seed < runs; seed++) {
      try {
        await _Simulation(seed).run();
      } catch (e, s) {
        Error.throwWithStackTrace('Seed $seed: $e', s);
      }
    }
  });
}

String _key(String id, String field, Object? value) => '$id.$field=$value';

class _User {
  _User(this.name, this.device);

  final String name;
  final Device device;

  /// Values typed here that this user still wants, by record and field.
  final wanted = <String, Map<String, Object?>>{};

  /// When this user first saw a value.
  final seen = <String, int>{};

  /// When this user last made up their mind about a field.
  final decidedAt = <String, int>{};

  /// Values this user replaced or deleted.
  final replaced = <String>{};
}

class _Simulation {
  _Simulation(this.seed) : random = Random(seed);

  static const ids = ['A', 'B', 'C'];
  static const fields = ['x', 'y', 'z'];

  final int seed;
  final Random random;
  final server = InMemorySyncServer(pageSize: 2);
  final clock = TestClock();
  late final users = [
    for (final name in ['Asha', 'Ben', 'Chen'])
      _User(name, Device(server, clock: clock)),
  ];

  /// Every value the server ever had.
  final reached = <String>{};

  /// Values someone brought back on purpose.
  final broughtBack = <String>{};

  final _serverCopy = <String, Fields>{};
  late _User _active;
  int _now = 0;
  int _next = 0;

  Future<void> run() async {
    server.onChange = _onServerChange;
    for (var step = 0; step < 60; step++) {
      await _act(users[random.nextInt(users.length)]);
      clock.advance(Duration(seconds: random.nextInt(60)));
    }
    await _settle();
    await _checkEnd();
  }

  void _onServerChange() {
    for (final record in server.records) {
      final id = record.ref.id;
      final before = _serverCopy[id] ?? const {};
      before.forEach((field, value) {
        if (FieldValue.of(record.fields, field) == FieldValue(value)) return;
        final key = _key(id, field, value);
        final seen = _active.seen[key];
        final decided = _active.decidedAt['$id.$field'];
        if (seen == null || decided == null || seen > decided) {
          fail('${_active.name} overwrote $key without having seen it');
        }
      });
      record.fields.forEach((f, v) {
        reached.add(_key(id, f, v));
        if (f == 'photo') expect(server.files, contains(v));
      });
      _serverCopy[id] = record.fields;
    }
  }

  /// Notes what [user] has on the screen.
  Future<void> _look(_User user) async {
    _now++;
    for (final record in await user.device.jobs.getAll()) {
      record.fields.forEach(
        (f, v) => user.seen.putIfAbsent(_key(record.id, f, v), () => _now),
      );
    }
  }

  Future<void> _act(_User user) async {
    _active = user;
    final id = ids[random.nextInt(ids.length)];
    switch (random.nextInt(13)) {
      case < 5:
        await _type(user, id);
      case 5:
        await _delete(user, id);
      case 6:
        await _change(user, id, remove: [fields[random.nextInt(3)]]);
      case 7:
        await _undo(user, id);
      case 8:
        user.device.network.condition =
            NetworkCondition.values[random.nextInt(3)];
      case 9:
        await _decide(user);
      default:
        // Now and then the user types while the pass is running.
        if (random.nextBool()) {
          user.device.spy.after = (_) async {
            user.device.spy.after = null;
            await (random.nextBool() ? _type(user, id) : _undo(user, id));
          };
        }
        await user.device.syncNow();
        user.device.spy.after = null;
    }
    await _look(user);
  }

  Future<void> _type(_User user, String id) async {
    final changes = {
      for (final f in fields)
        if (random.nextInt(3) == 0) f: 'v${_next++}',
    };
    if (changes.isEmpty) return;
    final files = <String>[];
    if (random.nextInt(4) == 0) {
      final file = changes['photo'] = 'f${_next++}';
      user.device.files[file] = Uint8List(1);
      files.add(file);
    }
    await _change(user, id, set: changes, files: files);
  }

  /// Puts a field back to the last value the server confirmed.
  Future<void> _undo(_User user, String id) async {
    final row = await user.device.store.getRecord(RecordRef('jobs', id));
    final base = row?.base;
    if (row?.local == null || base == null) return;
    final field = fields[random.nextInt(3)];
    if (jsonEquals(base[field], row!.local![field])) return;
    if (base.containsKey(field)) {
      broughtBack.add(_key(id, field, base[field]));
      await _change(user, id, set: {field: base[field]});
    } else {
      await _change(user, id, remove: [field]);
    }
  }

  Future<void> _change(
    _User user,
    String id, {
    Fields set = const {},
    List<String> remove = const [],
    List<String> files = const [],
  }) async {
    await _look(user);
    final jobs = user.device.jobs;
    final current = (await jobs.get(id))?.fields;
    if (current == null && set.isEmpty) return;
    for (final field in [...set.keys, ...remove]) {
      if (current != null && current.containsKey(field)) {
        user.replaced.add(_key(id, field, current[field]));
      }
      user.decidedAt['$id.$field'] = _now;
      user.wanted[id]?.remove(field);
    }
    set.forEach((f, v) => user.replaced.remove(_key(id, f, v)));
    user.wanted.putIfAbsent(id, () => {}).addAll(set);
    if (current == null) {
      await jobs.create(set, id: id, files: files);
    } else {
      await jobs.update(id, set, remove: remove, files: files);
    }
  }

  Future<void> _delete(_User user, String id) async {
    await _look(user);
    final current = await user.device.jobs.get(id);
    if (current == null) return;
    for (final MapEntry(key: field, :value) in current.fields.entries) {
      user.replaced.add(_key(id, field, value));
    }
    for (final field in [...fields, 'photo']) {
      user.decidedAt['$id.$field'] = _now;
    }
    user.wanted.remove(id);
    await user.device.jobs.delete(id);
  }

  Future<void> _decide(_User user) async {
    final sync = user.device.sync;
    for (final conflict in await user.device.conflicts()) {
      final id = conflict.ref.id;
      _now++;
      void show(String field, FieldValue remote) {
        if (!remote.isPresent) return;
        user.seen.putIfAbsent(_key(id, field, remote.value), () => _now);
      }

      void takeRemote(String field, FieldValue remote) {
        user.wanted[id]?.remove(field);
        user.replaced.remove(_key(id, field, remote.value));
      }

      if (conflict.isDeleteConflict) {
        final remote = conflict.remote ?? const {};
        final keep = random.nextBool();
        for (final field in [...fields, 'photo']) {
          final theirs = FieldValue.of(remote, field);
          show(field, theirs);
          if (keep) {
            user.decidedAt['$id.$field'] = _now;
          } else {
            takeRemote(field, theirs);
          }
        }
        if (keep) {
          conflict.local?.forEach((f, v) => broughtBack.add(_key(id, f, v)));
          await sync.keepLocal(conflict);
        } else {
          await sync.keepRemote(conflict);
        }
        continue;
      }

      final choices = <String, Choice>{};
      for (final c in conflict.fields) {
        show(c.field, c.remote);
        if (random.nextBool()) {
          choices[c.field] = Choice.local;
          user.decidedAt['$id.${c.field}'] = _now;
        } else {
          choices[c.field] = Choice.remote;
          takeRemote(c.field, c.remote);
        }
      }
      await sync.resolve(conflict, choices);
    }
  }

  /// Everyone gets a good network and decides on every conflict.
  Future<void> _settle() async {
    for (final user in users) {
      user.device.online = true;
    }
    for (var round = 0; round < 40; round++) {
      clock.advance(const Duration(minutes: 10));
      var idle = true;
      for (final user in users) {
        _active = user;
        await user.device.sync.retryFailed();
        await _decide(user);
        final report = await user.device.syncNow();
        idle =
            idle &&
            '$report' == '${const SyncReport()}' &&
            (await user.device.queue()).isEmpty;
      }
      if (idle) return;
    }
    fail('Still busy after 40 rounds');
  }

  Future<void> _checkEnd() async {
    final expected = {
      for (final r in server.records)
        if (!r.deleted) r.ref.id: r.fields,
    };
    for (final user in users) {
      final all = await user.device.jobs.getAll();
      expect({for (final r in all) r.id: r.fields}, expected);
      expect(all.every((r) => r.state == SyncState.synced), isTrue);
      user.wanted.forEach((id, values) {
        values.forEach((field, value) {
          expect(reached, contains(_key(id, field, value)));
        });
      });
      expected.forEach((id, values) {
        values.forEach((field, value) {
          final key = _key(id, field, value);
          if (broughtBack.contains(key)) return;
          expect(
            user.replaced,
            isNot(contains(key)),
            reason: '${user.name} had replaced it',
          );
        });
      });
    }
  }
}
