/// The fields of a record: JSON values keyed by field name.
///
/// Values may be `null`, [bool], [num], [String], or a [List] or [Map] of
/// those. A field set to `null` is not the same as a field that is missing.
typedef Fields = Map<String, Object?>;

/// Whether two JSON values are equal, looking inside lists and maps.
bool jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !jsonEquals(a[key], b[key])) return false;
    }
    return true;
  }
  return a == b;
}

/// An unmodifiable deep copy of [fields].
///
/// Throws an [ArgumentError] if a value can't be written as JSON, so a
/// `DateTime` fails where it is saved and not later, during a sync.
Fields freezeFields(Map<String, Object?> fields) => Map.unmodifiable({
  for (final e in fields.entries) e.key: _freeze(e.value, e.key),
});

Object? _freeze(Object? value, String path) => switch (value) {
  null || bool() || String() || int() => value,
  final double d when d.isFinite => d,
  final List<Object?> list => List<Object?>.unmodifiable([
    for (final (i, v) in list.indexed) _freeze(v, '$path[$i]'),
  ]),
  final Map<Object?, Object?> map => Map<String, Object?>.unmodifiable({
    for (final e in map.entries)
      _key(e.key, path): _freeze(e.value, '$path.${e.key}'),
  }),
  _ => throw ArgumentError.value(value, path, 'Not a JSON value'),
};

String _key(Object? key, String path) => key is String
    ? key
    : throw ArgumentError.value(key, path, 'Map keys must be strings');

/// Reads a JSON object out of decoded JSON.
Map<String, Object?> asObject(Object? json) =>
    Map<String, Object?>.from(json! as Map);
