import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/downloads/application/engine_upkeep.dart';

void main() {
  final now = DateTime.utc(2026, 12, 18);

  test('parses Maven lastUpdated', () {
    expect(
      parseMavenLastUpdated('<lastUpdated>20251116193837</lastUpdated>'),
      DateTime.utc(2025, 11, 16),
    );
    expect(parseMavenLastUpdated('<metadata/>'), isNull);
  });

  test('warns only for stale projects', () {
    expect(
      staleWarning(now, DateTime.utc(2026, 12, 1), DateTime.utc(2026, 6, 1)),
      isNull,
    );
    final w = staleWarning(
      now,
      DateTime.utc(2026, 1, 1),
      DateTime.utc(2026, 6, 1),
    )!;
    expect(w, contains('yt-dlp: last release 2026-01-01'));
    expect(w, isNot(contains('youtubedl-android')));
    expect(
      staleWarning(now, null, DateTime.utc(2025, 11, 16)),
      contains('youtubedl-android: last release 2025-11-16'),
    );
  });
}
