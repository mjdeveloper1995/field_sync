import 'dart:convert';
import 'dart:typed_data';

import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:test/test.dart';

const ref = RecordRef('jobs', 'J1');

PushRequest put(int baseVersion, String key, Fields set) => PushRequest(
  ref: ref,
  baseVersion: baseVersion,
  idempotencyKey: key,
  patch: FieldPatch(set: set),
);

void main() {
  late InMemorySyncServer server;
  setUp(() => server = InMemorySyncServer());

  test('applies a change made on the current version', () {
    final first = server.push(put(0, 'a', {'x': 1}));
    expect(first, isA<PushAccepted>());
    expect(first.record.version, 1);
    server.push(put(1, 'b', {'y': 2}));
    expect(server.read('jobs', 'J1'), {'x': 1, 'y': 2});
  });

  test('reports a conflict for an old version and changes nothing', () {
    server.push(put(0, 'a', {'x': 1}));
    final result = server.push(put(0, 'b', {'x': 2}));
    expect(result, isA<PushConflict>());
    expect(result.record.fields, {'x': 1});
  });

  test('answers a repeated key with the first answer', () {
    server.push(put(0, 'a', {'x': 1}));
    server.push(put(1, 'b', {'x': 2}));
    final again = server.push(put(0, 'a', {'x': 1}));
    expect(again, isA<PushAccepted>());
    expect(again.record.version, 1);
    expect(server.read('jobs', 'J1'), {'x': 2});
  });

  test('a deleted record can be written again', () {
    server.push(put(0, 'a', {'x': 1}));
    server.push(
      const PushRequest.delete(ref: ref, baseVersion: 1, idempotencyKey: 'b'),
    );
    expect(server.read('jobs', 'J1'), isNull);
    server.push(put(2, 'c', {'y': 1}));
    expect(server.read('jobs', 'J1'), {'y': 1});
  });

  test('refuses what validate refuses, and versions it never had', () {
    final strict = InMemorySyncServer(validate: (r) => 'No');
    expect(
      () => strict.push(put(0, 'a', {})),
      throwsA(isA<SyncRejectedException>()),
    );
    expect(
      () => server.push(put(7, 'a', {})),
      throwsA(isA<SyncRejectedException>()),
    );
  });

  test('pulls each changed record once, in pages', () {
    final small = InMemorySyncServer(pageSize: 2);
    for (var i = 0; i < 5; i++) {
      small.edit('jobs', 'J$i', {'n': i});
    }
    small.edit('jobs', 'J0', {'n': 10});
    small.delete('jobs', 'J1');

    final seen = <String>[];
    String? cursor;
    PullPage page;
    do {
      page = small.pull(cursor);
      cursor = page.cursor;
      seen.addAll(page.records.map((r) => r.ref.id));
    } while (page.hasMore);
    expect(seen, ['J2', 'J3', 'J4', 'J0', 'J1']);
    expect(small.pull(cursor).records, isEmpty);
    expect(small.pull(cursor).cursor, cursor);
  });

  test('can be saved and restored, answers included', () {
    server.push(put(0, 'a', {'x': 1}));
    server.putFile('f', Uint8List.fromList([1, 2]));
    final copy = InMemorySyncServer()
      ..restore(
        jsonDecode(jsonEncode(server.toJson())) as Map<String, Object?>,
      );
    expect(copy.toJson(), server.toJson());
    expect(copy.push(put(0, 'a', {'x': 1})).record.version, 1);
    expect(copy.pull(null).records, hasLength(1));
  });
}
