import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/downloads/application/playlist_sync.dart';
import 'package:projectaudio/features/downloads/domain/media_downloader.dart';

void main() {
  test('saved playlists round-trip through JSON', () {
    final list = [
      const SyncedPlaylist(
        id: 'a',
        url: 'https://y/list=1',
        title: 'One',
        format: AudioFormatChoice.mp3,
        lastSyncMs: 5,
      ),
      const SyncedPlaylist(
        id: 'b',
        url: 'https://y/list=2',
        title: 'Two',
        auto: false,
      ),
    ];
    final back = decodeSyncedPlaylists(encodeSyncedPlaylists(list));
    expect(back.map((p) => p.id), ['a', 'b']);
    expect(back.first.format, AudioFormatChoice.mp3);
    expect(back.first.lastSyncMs, 5);
    expect(back.last.auto, isFalse);
    expect(decodeSyncedPlaylists('garbage'), isEmpty);
  });

  test('only auto playlists past the interval are due', () {
    final now = DateTime.fromMillisecondsSinceEpoch(10 * 3600000);
    final list = [
      const SyncedPlaylist(id: 'never', url: 'u1', title: '1'),
      const SyncedPlaylist(id: 'old', url: 'u2', title: '2', lastSyncMs: 0),
      SyncedPlaylist(
        id: 'fresh',
        url: 'u3',
        title: '3',
        lastSyncMs: now.millisecondsSinceEpoch - 3600000,
      ),
      const SyncedPlaylist(id: 'off', url: 'u4', title: '4', auto: false),
    ];
    expect(duePlaylists(list, now, const Duration(hours: 6)).map((p) => p.id), [
      'never',
      'old',
    ]);
  });
}
