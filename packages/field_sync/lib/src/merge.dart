import 'json.dart';

/// One side's value for a field, which may be missing altogether.
class FieldValue {
  /// A field that is present, possibly with the value `null`.
  const FieldValue(this.value) : isPresent = true;

  /// A field that does not exist.
  const FieldValue.missing() : value = null, isPresent = false;

  /// Reads [field] out of [fields].
  factory FieldValue.of(Fields fields, String field) =>
      fields.containsKey(field)
      ? FieldValue(fields[field])
      : const FieldValue.missing();

  /// The value, or `null` when the field is missing.
  final Object? value;

  /// Whether the field exists.
  final bool isPresent;

  @override
  bool operator ==(Object other) =>
      other is FieldValue &&
      other.isPresent == isPresent &&
      jsonEquals(other.value, value);

  @override
  int get hashCode => isPresent.hashCode;

  @override
  String toString() => isPresent ? '$value' : '(missing)';
}

/// A field that both sides changed to different values.
class FieldConflict {
  /// Creates a conflict on [field].
  const FieldConflict({
    required this.field,
    required this.base,
    required this.local,
    required this.remote,
  });

  /// The name of the field.
  final String field;

  /// The value both sides started from.
  final FieldValue base;

  /// The value on this device.
  final FieldValue local;

  /// The value on the server.
  final FieldValue remote;

  @override
  String toString() =>
      'FieldConflict($field: base $base, local $local, remote $remote)';
}

/// The outcome of [threeWayMerge].
class MergeResult {
  /// Creates a result.
  const MergeResult(this.merged, this.conflicts);

  /// The merged fields. A field in [conflicts] holds the local value.
  final Fields merged;

  /// The fields that need a decision, sorted by name.
  final List<FieldConflict> conflicts;

  /// Whether any field needs a decision.
  bool get hasConflicts => conflicts.isNotEmpty;
}

/// Merges [local] and [remote], which both started from [base].
///
/// A field that only one side changed takes that side's value. A field that
/// both sides changed to the same value takes it. A field that both sides
/// changed differently is reported in [MergeResult.conflicts]. Removing a
/// field counts as a change.
///
/// Fields are the unit of merging: a list or a nested map is one value.
MergeResult threeWayMerge({
  required Fields base,
  required Fields local,
  required Fields remote,
}) {
  final merged = <String, Object?>{};
  final conflicts = <FieldConflict>[];
  final names = {...base.keys, ...local.keys, ...remote.keys}.toList()..sort();
  for (final field in names) {
    final b = FieldValue.of(base, field);
    final l = FieldValue.of(local, field);
    final r = FieldValue.of(remote, field);
    final FieldValue result;
    if (l == b) {
      result = r;
    } else {
      result = l;
      if (r != b && r != l) {
        conflicts.add(
          FieldConflict(field: field, base: b, local: l, remote: r),
        );
      }
    }
    if (result.isPresent) merged[field] = result.value;
  }
  return MergeResult(Map.unmodifiable(merged), List.unmodifiable(conflicts));
}

/// The difference between two versions of a record's fields.
class FieldPatch {
  /// Creates a patch.
  const FieldPatch({this.set = const {}, this.unset = const {}});

  /// The patch that turns [from] into [to].
  factory FieldPatch.between(Fields from, Fields to) => FieldPatch(
    set: Map.unmodifiable({
      for (final e in to.entries)
        if (!from.containsKey(e.key) || !jsonEquals(from[e.key], e.value))
          e.key: e.value,
    }),
    unset: Set.unmodifiable({
      for (final key in from.keys)
        if (!to.containsKey(key)) key,
    }),
  );

  /// Reads the form written by [toJson].
  factory FieldPatch.fromJson(Map<String, Object?> json) => FieldPatch(
    set: freezeFields(asObject(json['set'])),
    unset: Set.unmodifiable((json['unset']! as List).cast<String>()),
  );

  /// Fields to write, with their new values.
  final Fields set;

  /// Fields to remove.
  final Set<String> unset;

  /// Whether the patch changes nothing.
  bool get isEmpty => set.isEmpty && unset.isEmpty;

  /// Returns [fields] with this patch applied.
  Fields applyTo(Fields fields) => Map.unmodifiable({
    for (final e in fields.entries)
      if (!unset.contains(e.key)) e.key: e.value,
    ...set,
  });

  /// The JSON form.
  Map<String, Object?> toJson() => {'set': set, 'unset': unset.toList()};

  @override
  String toString() => 'FieldPatch(set: $set, unset: $unset)';
}
