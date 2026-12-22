import 'dart:math';

/// How long to wait between failed attempts, and when to stop.
///
/// The wait doubles each time up to [maxDelay]. The actual wait is a random
/// part of it, so that many devices don't all retry in the same second.
class Backoff {
  /// Creates a policy.
  Backoff({
    this.initialDelay = const Duration(seconds: 2),
    this.maxDelay = const Duration(minutes: 5),
    this.maxAttempts = 8,
    Random? random,
  }) : assert(maxAttempts > 0, 'maxAttempts must be positive'),
       _random = random ?? Random();

  /// The longest wait after the first failure.
  final Duration initialDelay;

  /// The longest wait after any failure.
  final Duration maxDelay;

  /// After this many failures the item is marked as failed and waits for
  /// `retryFailed` or a new edit.
  final int maxAttempts;

  final Random _random;

  /// The longest wait after [attempts] failures.
  Duration ceiling(int attempts) {
    final ms =
        initialDelay.inMilliseconds * pow(2, min(max(attempts - 1, 0), 30));
    return ms >= maxDelay.inMilliseconds
        ? maxDelay
        : Duration(milliseconds: ms.toInt());
  }

  /// The wait after [attempts] failures: between 10% and 100% of [ceiling].
  Duration delay(int attempts) =>
      ceiling(attempts) * (0.1 + 0.9 * _random.nextDouble());
}
