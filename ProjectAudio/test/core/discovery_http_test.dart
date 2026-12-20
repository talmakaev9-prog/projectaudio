import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/core/net/discovery_http.dart';
import 'package:projectaudio/features/downloads/application/download_queue.dart'
    show defaultRateLimit, rateLimitArg;

void main() {
  group('NetworkPriority', () {
    const grace = Duration(milliseconds: 60);

    test('idle: downloads go at once', () async {
      final p = NetworkPriority(grace: grace);
      final sw = Stopwatch()..start();
      await p.waitForQuiet();
      expect(sw.elapsedMilliseconds, lessThan(50));
    });

    test('downloads wait while discovery is busy, then the grace', () async {
      final p = NetworkPriority(grace: grace);
      final request = Completer<void>();
      final running = p.run(() => request.future);
      var released = false;
      final waiting = p.waitForQuiet().then((_) => released = true);

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(released, isFalse); // request still in flight

      request.complete();
      await running;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(released, isFalse); // inside the grace period

      await waiting.timeout(const Duration(seconds: 2));
      expect(released, isTrue);
    });

    test('the wait is bounded', () async {
      final p = NetworkPriority(grace: grace);
      final never = Completer<void>();
      unawaited(p.run(() => never.future));
      final sw = Stopwatch()..start();
      await p.waitForQuiet(maxWait: const Duration(milliseconds: 150));
      expect(sw.elapsedMilliseconds, inInclusiveRange(140, 1200));
    });

    test('errors still release the gate', () async {
      final p = NetworkPriority(grace: grace);
      await expectLater(
        p.run<void>(() async => throw StateError('x')),
        throwsStateError,
      );
      await p.waitForQuiet().timeout(const Duration(seconds: 2));
    });
  });

  test('download speed limit setting → yt-dlp --limit-rate', () {
    expect(rateLimitArg(null), defaultRateLimit);
    expect(rateLimitArg(''), defaultRateLimit);
    expect(rateLimitArg('none'), isNull);
    expect(rateLimitArg('1M'), '1M');
  });
}
