import 'package:field_sync/field_sync.dart';
import 'package:test/test.dart';

MergeResult merge(Fields base, Fields local, Fields remote) =>
    threeWayMerge(base: base, local: local, remote: remote);

void main() {
  group('threeWayMerge', () {
    test('takes the change of whichever side made one', () {
      final result = merge({'a': 1, 'b': 1, 'c': 1}, {'a': 2, 'b': 1, 'c': 1}, {
        'a': 1,
        'b': 2,
        'c': 1,
      });
      expect(result.merged, {'a': 2, 'b': 2, 'c': 1});
      expect(result.hasConflicts, isFalse);
    });

    test('the same change on both sides is no conflict', () {
      final result = merge(
        {'tags': <Object>[]},
        {
          'tags': [
            {'x': 1},
          ],
        },
        {
          'tags': [
            {'x': 1},
          ],
        },
      );
      expect(result.hasConflicts, isFalse);
    });

    test('different changes to one field are a conflict', () {
      final result = merge({'a': 1}, {'a': 2}, {'a': 3});
      final conflict = result.conflicts.single;
      expect(conflict.field, 'a');
      expect(conflict.base, const FieldValue(1));
      expect(conflict.local, const FieldValue(2));
      expect(conflict.remote, const FieldValue(3));
      expect(result.merged, {'a': 2});
    });

    test('added and removed fields count as changes', () {
      expect(merge({'a': 1}, {'a': 1, 'b': 2}, {}).merged, {'b': 2});
      expect(
        merge({'a': 1}, {}, {'a': 2}).conflicts.single.local,
        const FieldValue.missing(),
      );
      expect(merge({}, {'a': 1}, {'a': 2}).hasConflicts, isTrue);
    });

    test('null and missing are different', () {
      expect(merge({'a': 1}, {'a': null}, {'a': 1}).merged, {'a': null});
      expect(merge({'a': 1}, {'a': null}, {}).hasConflicts, isTrue);
      expect(merge({}, {'a': null}, {}).merged, {'a': null});
    });

    test('conflicts are sorted by field', () {
      final result = merge({}, {'b': 1, 'a': 1}, {'a': 2, 'b': 2});
      expect(result.conflicts.map((c) => c.field), ['a', 'b']);
    });
  });

  group('FieldPatch', () {
    test('turns one version into the other', () {
      const from = {'a': 1, 'b': 2, 'c': null};
      const to = {'a': 1, 'b': null, 'd': 4};
      final patch = FieldPatch.between(from, to);
      expect(patch.set, {'b': null, 'd': 4});
      expect(patch.unset, {'c'});
      expect(patch.applyTo(from), to);
      expect(FieldPatch.fromJson(patch.toJson()).applyTo(from), to);
    });

    test('is empty between equal versions', () {
      const fields = {
        'a': [
          {'b': 1},
        ],
      };
      expect(FieldPatch.between(fields, {...fields}).isEmpty, isTrue);
    });
  });
}
