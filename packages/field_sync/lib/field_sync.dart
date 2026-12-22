/// An offline-first sync engine: edits queue offline, merge field by field,
/// and real conflicts wait for a person to decide.
///
/// Start with [FieldSync].
library;

export 'src/backoff.dart';
export 'src/conflict.dart' hide conflictOf;
export 'src/engine.dart' show FileReader;
export 'src/events.dart';
export 'src/field_sync.dart';
export 'src/json.dart' show Fields;
export 'src/merge.dart';
export 'src/protocol.dart';
export 'src/store.dart';
export 'src/stored.dart';
