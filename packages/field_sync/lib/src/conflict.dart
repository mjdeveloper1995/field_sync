import 'json.dart';
import 'merge.dart';
import 'protocol.dart';
import 'stored.dart';

/// What to do with one conflicting field.
sealed class Choice {
  const Choice();

  /// Keep this device's value.
  static const Choice local = _Local();

  /// Take the server's value.
  static const Choice remote = _Remote();

  /// Use another value, such as one the user typed in.
  const factory Choice.value(Object? value) = _Value;

  /// The value this choice picks.
  FieldValue pick(FieldConflict conflict);
}

final class _Local extends Choice {
  const _Local();
  @override
  FieldValue pick(FieldConflict conflict) => conflict.local;
}

final class _Remote extends Choice {
  const _Remote();
  @override
  FieldValue pick(FieldConflict conflict) => conflict.remote;
}

final class _Value extends Choice {
  const _Value(this.value);
  final Object? value;
  @override
  FieldValue pick(FieldConflict conflict) => FieldValue(value);
}

/// A record that this device and the server changed in ways that can't be
/// combined. It isn't sent until someone decides; everything else keeps
/// syncing.
class RecordConflict {
  const RecordConflict._({
    required this.ref,
    required this.base,
    required this.local,
    required this.remote,
    required this.remoteVersion,
    required this.fields,
  });

  /// Which record it is.
  final RecordRef ref;

  /// The copy both sides started from, or `null` if there was none.
  final Fields? base;

  /// This device's copy, or `null` if it was deleted here.
  final Fields? local;

  /// The server's copy, or `null` if it was deleted there.
  final Fields? remote;

  /// The server version of [remote].
  final int remoteVersion;

  /// The fields that need a decision. Empty when one side deleted the record
  /// and the other side changed it.
  final List<FieldConflict> fields;

  /// Whether one side deleted the record and the other side changed it.
  bool get isDeleteConflict => local == null || remote == null;

  @override
  String toString() =>
      'RecordConflict($ref, '
      '${isDeleteConflict ? 'deleted on one side' : fields})';
}

/// The conflict in [row], or `null` if it has none.
RecordConflict? conflictOf(StoredRecord row) {
  final remote = row.remote;
  if (remote == null || !row.isConflicted) return null;
  final local = row.local;
  return RecordConflict._(
    ref: row.ref,
    base: row.base,
    local: local,
    remote: remote.deleted ? null : remote.fields,
    remoteVersion: remote.version,
    fields: local == null || remote.deleted
        ? const []
        : threeWayMerge(
            base: row.base ?? const {},
            local: local,
            remote: remote.fields,
          ).conflicts,
  );
}

/// The conflict changed since the app read it, so a decision made on the old
/// one was not applied. Show the new one.
class StaleConflictException implements Exception {
  /// Creates the exception.
  const StaleConflictException(this.ref);

  /// The record.
  final RecordRef ref;

  @override
  String toString() => 'The conflict on $ref has changed';
}
