/// The car browse tree (Android Auto + CarPlay) against an in-memory DB.
library;

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/core/services/prefs_service.dart';
import 'package:projectaudio/data/audio/media_library.dart';
import 'package:projectaudio/data/audio/playback_source.dart';
import 'package:projectaudio/data/audio/playback_source_resolver.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/data/repositories/podcast_repository.dart';
import 'package:projectaudio/data/repositories/station_repository.dart';
import 'package:projectaudio/data/repositories/track_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late AppDatabase db;
  late TrackRepository tracks;
  late StationRepository stations;
  late MediaLibrary library;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await PrefsService.create();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    tracks = TrackRepository(db);
    stations = StationRepository(db);
    library = MediaLibrary(
      tracks: tracks,
      stations: stations,
      podcasts: PodcastRepository(db),
      resolver: PlaybackSourceResolver(db, prefs),
    );
  });

  tearDown(() => db.close());

  test('root lists the folders, none playable', () async {
    final root = await library.children(MediaLibrary.root);
    expect(root.map((i) => i.id), [
      MediaLibrary.favorites,
      MediaLibrary.recentStations,
      MediaLibrary.playlistsId,
      MediaLibrary.podcastsId,
      MediaLibrary.songs,
    ]);
    expect(root.every((i) => i.playable == false), isTrue);
  });

  test('a song from a playlist queues the whole playlist', () async {
    await tracks.upsertTracks(
      ['/m/a.mp3', '/m/b.mp3', '/m/c.mp3'],
      metadata: {
        '/m/a.mp3': const TrackMetadata(title: 'A'),
        '/m/b.mp3': const TrackMetadata(title: 'B'),
        '/m/c.mp3': const TrackMetadata(title: 'C'),
      },
    );
    final all = await tracks.getAll();
    final pl = await tracks.createPlaylist('Drive');
    for (final t in all) {
      await tracks.addToPlaylist(pl, t.id);
    }

    final playlists = await library.children(MediaLibrary.playlistsId);
    expect(playlists.single.id, 'playlist:$pl');
    expect(playlists.single.title, 'Drive');

    final songs = await library.children('playlist:$pl');
    expect(songs.map((s) => s.title), ['A', 'B', 'C']);
    expect(songs.every((s) => s.playable == true), isTrue);

    final r = await library.resolvePlay(songs[1].id);
    expect(r, isNotNull);
    expect(r!.queue.map((s) => s.title), ['A', 'B', 'C']);
    expect(r.index, 1);
    expect(r.queue[1].kind, PlaybackKind.track);
  });

  test('favorite stations are playable and live', () async {
    final id = await stations.upsertStation(
      source: 'radio_browser',
      name: 'Jazz FM',
      stationUuid: 'u1',
      streamUrl: 'https://j.fm/s',
    );
    await stations.setFavorite(id, true);

    final items = await library.children(MediaLibrary.favorites);
    expect(items.single.title, 'Jazz FM');
    expect(items.single.isLive, isTrue);

    final r = await library.resolvePlay(items.single.id);
    expect(r!.queue.single.uri, 'https://j.fm/s');
    expect(r.queue.single.isLive, isTrue);
  });

  test('search finds stations and songs', () async {
    await tracks.upsertTracks(
      ['/m/x.mp3'],
      metadata: {'/m/x.mp3': const TrackMetadata(title: 'Night Jazz')},
    );
    final id = await stations.upsertStation(
      source: 'radio_browser',
      name: 'Jazz FM',
      stationUuid: 'u1',
      streamUrl: 'https://j.fm/s',
    );
    await stations.setFavorite(id, true);
    final hits = await library.search('jazz');
    expect(hits.map((h) => h.title), containsAll(['Jazz FM', 'Night Jazz']));
  });

  test('unknown ids resolve to nothing', () async {
    expect(await library.resolvePlay('playlists'), isNull);
    expect(await library.resolvePlay('playlist:99|track:/nope'), isNull);
  });
}
