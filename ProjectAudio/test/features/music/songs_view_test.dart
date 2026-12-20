import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/features/music/application/songs_view.dart';

Track _t(
  int id,
  String path, {
  String? title,
  String? artist,
  String? album,
  int? durationMs,
  int plays = 0,
  int addedMs = 0,
}) => Track(
  id: id,
  path: path,
  title: title,
  artist: artist,
  album: album,
  durationMs: durationMs,
  playCount: plays,
  addedMs: addedMs,
);

void main() {
  final now = DateTime(2026, 12, 7);
  final recent = now.subtract(const Duration(days: 3)).millisecondsSinceEpoch;
  final old = now.subtract(const Duration(days: 90)).millisecondsSinceEpoch;

  final library = [
    _t(
      1,
      '/m/Music/b.mp3',
      title: 'Bravo',
      artist: 'Zed',
      durationMs: 200000,
      plays: 3,
      addedMs: old,
    ),
    _t(
      2,
      '/m/YouTube/a.m4a',
      title: 'alpha',
      artist: 'Amy',
      durationMs: 100000,
      addedMs: recent,
    ),
    _t(
      3,
      '/m/SoundCloud/Set/c.mp3',
      title: 'Charlie',
      artist: 'Amy',
      album: 'Live',
      durationMs: 300000,
      plays: 1,
      addedMs: old,
    ),
  ];

  List<int> ids(SongsView v) =>
      applySongsView(library, v, now: now).map((t) => t.id).toList();

  test('default: title A–Z, case-insensitive', () {
    expect(ids(const SongsView()), [2, 1, 3]);
  });

  test('search matches title, artist, album and file name', () {
    expect(ids(const SongsView(query: 'amy')), [2, 3]);
    expect(ids(const SongsView(query: 'live')), [3]);
    expect(ids(const SongsView(query: 'b.mp3')), [1]);
  });

  test('filters by download folder, recency and plays', () {
    expect(ids(const SongsView(filter: SongFilter.youtube)), [2]);
    expect(ids(const SongsView(filter: SongFilter.soundcloud)), [3]);
    expect(ids(const SongsView(filter: SongFilter.recent)), [2]);
    expect(ids(const SongsView(filter: SongFilter.unplayed)), [2]);
  });

  test('sorts with title as the tie-breaker', () {
    expect(ids(const SongsView(sort: SongSort.artist)), [2, 3, 1]);
    expect(ids(const SongsView(sort: SongSort.duration, descending: true)), [
      3,
      1,
      2,
    ]);
    expect(ids(const SongsView(sort: SongSort.plays, descending: true)), [
      1,
      3,
      2,
    ]);
  });

  test('picking the active sort flips it; a new sort uses its default', () {
    const v = SongsView();
    expect(v.withSort(SongSort.title).descending, isTrue);
    final added = v.withSort(SongSort.added);
    expect(added.sort, SongSort.added);
    expect(added.descending, isTrue);
    expect(v.isDefault, isTrue);
    expect(added.isDefault, isFalse);
  });
}
