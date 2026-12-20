import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/core/share/share_content.dart';
import 'package:projectaudio/data/db/app_database.dart';

void main() {
  test('one song shares its file with "Title — Artist"', () {
    const t = Track(
      id: 1,
      path: '/m/song.mp3',
      title: 'Song',
      artist: 'Band',
      playCount: 0,
      addedMs: 0,
    );
    final c = shareTracks([t]);
    expect(c.files, ['/m/song.mp3']);
    expect(c.plainText, 'Song — Band');
  });

  test('several songs share all files under a count title', () {
    const a = Track(id: 1, path: '/a.mp3', playCount: 0, addedMs: 0);
    const b = Track(id: 2, path: '/b.mp3', playCount: 0, addedMs: 0);
    final c = shareTracks([a, b]);
    expect(c.title, '2 songs');
    expect(c.files, ['/a.mp3', '/b.mp3']);
  });

  test('Radiko shares radiko.jp, never a proxy stream URL', () {
    final c = shareStation(
      name: 'TBS Radio',
      radikoStationId: 'TBS',
      streamUrl: 'https://proxy.example/v1/radiko/live/TBS.m3u8?k=secret',
    );
    expect(c.url, 'https://radiko.jp/#!/live/TBS');
    expect(c.plainText, isNot(contains('secret')));
  });

  test('internet radio prefers the homepage, then the stream', () {
    expect(
      shareStation(
        name: 'X',
        homepage: 'https://x.fm',
        streamUrl: 'https://s',
      ).url,
      'https://x.fm',
    );
    expect(shareStation(name: 'X', streamUrl: 'https://s').url, 'https://s');
    expect(
      shareStation(name: 'X', nowPlaying: 'Tune').plainText,
      'X (live radio) — now: Tune',
    );
  });

  test('a playlist is shared as a numbered list', () {
    const a = Track(
      id: 1,
      path: '/a.mp3',
      title: 'A',
      playCount: 0,
      addedMs: 0,
    );
    final c = sharePlaylist('Mix', [a]);
    expect(c.plainText, 'Mix · 1 song\n1. A');
    expect(c.files, isEmpty);
  });

  test('an episode shares the published audio, a show its feed', () {
    final e = shareEpisode(
      title: 'Ep 1',
      showTitle: 'Show',
      audioUrl: 'https://cdn/ep1.mp3',
    );
    expect(e.plainText, 'Ep 1 — Show\nhttps://cdn/ep1.mp3');
    const show = Podcast(
      id: 1,
      feedUrl: 'https://feed',
      title: 'Show',
      author: 'Host',
      subscribedMs: 0,
    );
    expect(shareShow(show).plainText, 'Show by Host\nhttps://feed');
  });
}
