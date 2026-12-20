import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/features/podcasts/presentation/show_screen.dart';

Episode _episode({
  int positionMs = 0,
  int? durationMs,
  bool completed = false,
}) => Episode(
  id: 1,
  podcastId: 1,
  guid: 'g',
  title: 'Episode',
  enclosureUrl: 'https://example.com/e.mp3',
  durationMs: durationMs,
  positionMs: positionMs,
  completed: completed,
  downloadStatus: 'queued',
  downloadedBytes: 0,
  addedMs: 0,
);

void main() {
  test('nothing for an episode not started', () {
    expect(episodeTimeLeft(_episode(durationMs: 3600000)), isNull);
  });

  test('minutes left, rounded up', () {
    expect(
      episodeTimeLeft(
        _episode(positionMs: 3600000 - 61000, durationMs: 3600000),
      ),
      '2 min left',
    );
  });

  test('nothing once played', () {
    expect(
      episodeTimeLeft(
        _episode(positionMs: 60000, durationMs: 3600000, completed: true),
      ),
      isNull,
    );
  });

  test('"Started" when the feed has no length', () {
    expect(episodeTimeLeft(_episode(positionMs: 60000)), 'Started');
  });
}
