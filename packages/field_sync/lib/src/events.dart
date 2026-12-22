import 'protocol.dart';

/// Something the engine did, for an activity log.
sealed class SyncEvent {
  const SyncEvent();
}

/// A local change was saved on the server.
final class ChangePushed extends SyncEvent {
  /// Creates the event.
  const ChangePushed(this.ref);

  /// The record.
  final RecordRef ref;
}

/// A server change was taken in without touching local edits.
final class ChangePulled extends SyncEvent {
  /// Creates the event.
  const ChangePulled(this.ref);

  /// The record.
  final RecordRef ref;
}

/// A server change was combined with local edits.
final class ChangesMerged extends SyncEvent {
  /// Creates the event.
  const ChangesMerged(this.ref);

  /// The record.
  final RecordRef ref;
}

/// A record now needs a decision, or its conflict has changed.
final class ConflictFound extends SyncEvent {
  /// Creates the event.
  const ConflictFound(this.ref);

  /// The record.
  final RecordRef ref;
}

/// A file reached the server.
final class FileUploaded extends SyncEvent {
  /// Creates the event.
  const FileUploaded(this.ref, this.fileId);

  /// The record that needs the file.
  final RecordRef ref;

  /// The file.
  final String fileId;
}

/// Sending a change or a file failed.
final class AttemptFailed extends SyncEvent {
  /// Creates the event.
  const AttemptFailed(
    this.ref, {
    required this.error,
    required this.attempts,
    required this.gaveUp,
    this.fileId,
  });

  /// The record.
  final RecordRef ref;

  /// The file, if it was an upload.
  final String? fileId;

  /// What went wrong.
  final Object error;

  /// How often it has failed so far.
  final int attempts;

  /// Whether the engine stopped retrying on its own.
  final bool gaveUp;
}

/// What one sync pass did.
class SyncReport {
  /// Creates a report.
  const SyncReport({
    this.uploaded = 0,
    this.pushed = 0,
    this.pulled = 0,
    this.merged = 0,
    this.conflicts = 0,
    this.failed = 0,
    this.unavailable,
    this.pullError,
  });

  /// Files uploaded.
  final int uploaded;

  /// Changes saved on the server.
  final int pushed;

  /// Records updated from the server.
  final int pulled;

  /// Records where both sides were combined.
  final int merged;

  /// Conflicts found.
  final int conflicts;

  /// Attempts that failed.
  final int failed;

  /// Set when the pass stopped because syncing wasn't possible.
  final SyncUnavailableException? unavailable;

  /// Set when fetching changes failed. The next pass tries again.
  final Object? pullError;

  /// Whether the pass ran to the end and nothing failed.
  bool get isComplete =>
      unavailable == null && pullError == null && failed == 0;

  @override
  String toString() =>
      'SyncReport(uploaded: $uploaded, pushed: $pushed, pulled: $pulled, '
      'merged: $merged, conflicts: $conflicts, failed: $failed'
      '${unavailable == null ? '' : ', unavailable: $unavailable'}'
      '${pullError == null ? '' : ', pullError: $pullError'})';
}
