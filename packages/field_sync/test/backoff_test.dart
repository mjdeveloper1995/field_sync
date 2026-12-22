import 'package:field_sync/field_sync.dart';
import 'package:test/test.dart';

void main() {
  test('the ceiling doubles up to the maximum', () {
    final backoff = Backoff();
    expect(
      [
        for (final n in [1, 2, 3, 8, 9, 500]) backoff.ceiling(n).inSeconds,
      ],
      [2, 4, 8, 256, 300, 300],
    );
  });

  test('the delay stays between 10% and 100% of the ceiling', () {
    final backoff = Backoff();
    final delays = {
      for (var i = 0; i < 1000; i++) backoff.delay(3).inMilliseconds,
    };
    expect(delays, everyElement(inInclusiveRange(800, 8000)));
    expect(delays.length, greaterThan(500));
  });
}
