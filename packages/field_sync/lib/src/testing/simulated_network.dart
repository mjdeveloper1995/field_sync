import 'dart:math';
import 'dart:typed_data';

import '../protocol.dart';

/// How a [SimulatedNetwork] behaves.
enum NetworkCondition {
  /// Every request goes through.
  online,

  /// Some requests fail, before or after they reached the server.
  flaky,

  /// No request gets out.
  offline,
}

/// Wraps a transport and makes the network as bad as you ask for.
///
/// In [NetworkCondition.flaky], half of the failures lose the *response*: the
/// server has saved the change, but the app can't know that. This is the case
/// that creates duplicates in many apps, and it is hard to test by hand.
class SimulatedNetwork implements SyncTransport {
  /// Wraps [inner].
  SimulatedNetwork(
    this.inner, {
    this.condition = NetworkCondition.online,
    this.failureRate = 0.4,
    this.latency = Duration.zero,
    Random? random,
  }) : _random = random ?? Random();

  /// The transport that does the real work.
  final SyncTransport inner;

  /// How the network behaves. Can be changed at any time.
  NetworkCondition condition;

  /// The share of requests that fail in [NetworkCondition.flaky].
  double failureRate;

  /// The average delay of a request that gets out.
  Duration latency;

  final Random _random;

  Future<T> _send<T>(Future<T> Function() request) async {
    if (condition == NetworkCondition.offline) {
      throw const SyncUnavailableException();
    }
    if (latency > Duration.zero) {
      await Future<void>.delayed(latency * (0.5 + _random.nextDouble()));
    }
    if (condition == NetworkCondition.flaky &&
        _random.nextDouble() < failureRate) {
      if (_random.nextBool()) {
        throw const SimulatedNetworkException('Request timed out');
      }
      await request();
      throw const SimulatedNetworkException('Connection lost, no response');
    }
    return request();
  }

  @override
  Future<PushResult> push(PushRequest request) =>
      _send(() => inner.push(request));

  @override
  Future<PullPage> pull(String? cursor) => _send(() => inner.pull(cursor));

  @override
  Future<void> uploadFile(String fileId, Uint8List bytes) =>
      _send(() => inner.uploadFile(fileId, bytes));
}

/// A failure made up by [SimulatedNetwork].
class SimulatedNetworkException implements Exception {
  /// Creates the exception.
  const SimulatedNetworkException(this.message);

  /// What went wrong.
  final String message;

  @override
  String toString() => message;
}
