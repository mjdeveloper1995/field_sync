import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:test/test.dart';

void main() {
  for (final MapEntry(key: name, value: check) in storeChecks.entries) {
    test('InMemorySyncStore $name', () async {
      final store = InMemorySyncStore();
      addTearDown(store.close);
      await check(store);
    });
  }
}
