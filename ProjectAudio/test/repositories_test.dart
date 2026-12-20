/// Repository unit tests against an in-memory drift database.
library;

import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/data/repositories/podcast_repository.dart';
import 'package:projectaudio/data/repositories/recording_repository.dart';
import 'package:projectaudio/data/repositories/station_repository.dart';
import 'package:projectaudio/data/repositories/track_repository.dart';

void main() {
  late AppDatabase db;
  late TrackRepository tracks;
  late StationRepository stations;
  late PodcastRepository podcasts;
  late RecordingRepository recordings;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    tracks = TrackRepository(db);
    stations = StationRepository(db);
    podcasts = PodcastRepository(db);
    recordings = RecordingRepository(db);
  });

  tearDown(() => db.close());

  group('TrackRepository', () {
    test('upsert + search + play count', () async {
      final id = await tracks.upsertTracks(['/music/a.mp3']);
      expect(id, 1);

      var all = await tracks.getAll();
      expect(all.single.path, '/music/a.mp3');
      expect(all.single.playCount, 0);

      // Upsert again keeps play count (insertOrReplace resets it — document).
      await tracks.upsertTracks(['/music/a.mp3']);
      all = await tracks.getAll();
      expect(all.length, 1);

      await tracks.recordPlay(all.single.id);
      all = await tracks.getAll();
      expect(all.single.playCount, 1);
      expect(all.single.lastPlayedMs, isNotNull);

      final found = await tracks.search('a.mp3');
      expect(found.length, 1);
    });

    test('upsert with metadata', () async {
      await tracks.upsertTracks(
        ['/music/b.flac'],
        metadata: {
          '/music/b.flac': const TrackMetadata(
            title: 'Song B',
            artist: 'Artist',
            album: 'Album',
            trackNumber: 3,
            durationMs: 200000,
          ),
        },
      );
      final t = (await tracks.getAll()).single;
      expect(t.title, 'Song B');
      expect(t.artist, 'Artist');
      expect(t.trackNumber, 3);
    });

    test('pruneMissing removes vanished files', () async {
      await tracks.upsertTracks(['/music/gone.mp3']);
      final removed = await tracks.pruneMissing();
      expect(removed.length, 1);
      expect(await tracks.getAll(), isEmpty);
    });

    test('syncPaths updates and deletes', () async {
      await tracks.upsertTracks(['/music/old.mp3']);
      await tracks.upsertTracks(['/music/gone.mp3']);
      final result = await tracks.syncPaths({
        '/music/old.mp3': '/music/new.mp3',
        '/music/gone.mp3': null,
      });
      expect(result.updated, 1);
      expect(result.deleted, 1);
      final all = await tracks.getAll();
      expect(all.single.path, '/music/new.mp3');
    });

    test('playlists CRUD + reorder', () async {
      await tracks.upsertTracks(['/music/1.mp3']);
      await tracks.upsertTracks(['/music/2.mp3']);
      final all = await tracks.getAll();
      final t1 = all.firstWhere((t) => t.path.endsWith('1.mp3'));
      final t2 = all.firstWhere((t) => t.path.endsWith('2.mp3'));

      final plId = await tracks.createPlaylist('Mix');
      await tracks.addToPlaylist(plId, t1.id);
      await tracks.addToPlaylist(plId, t2.id);
      // Duplicate add is a no-op.
      await tracks.addToPlaylist(plId, t1.id);

      var list = await tracks.playlistTracks(plId);
      expect(list.length, 2);

      await tracks.reorderPlaylist(plId, [t2.id, t1.id]);
      list = await tracks.playlistTracks(plId);
      expect(list.map((t) => t.path).toList(), [
        '/music/2.mp3',
        '/music/1.mp3',
      ]);

      await tracks.removeFromPlaylist(plId, t1.id);
      list = await tracks.playlistTracks(plId);
      expect(list.length, 1);

      await tracks.deletePlaylist(plId);
      expect(await tracks.playlists(), isEmpty);
    });

    test('playlist membership by playlist', () async {
      await tracks.upsertTracks(['/music/1.mp3', '/music/2.mp3']);
      final all = await tracks.getAll();
      final a = await tracks.createPlaylist('A');
      final b = await tracks.createPlaylist('B');
      await tracks.addToPlaylist(a, all[0].id);
      await tracks.addToPlaylist(a, all[1].id);
      await tracks.addToPlaylist(b, all[1].id);

      final m = await tracks.playlistMembership();
      expect(m[a], {all[0].id, all[1].id});
      expect(m[b], {all[1].id});
    });
  });

  group('StationRepository', () {
    test('upsert by (source, uuid) updates in place', () async {
      final id = await stations.upsertStation(
        source: 'radio_browser',
        stationUuid: 'abc',
        name: 'Station One',
        streamUrl: 'https://s1.stream',
        bitrate: 128,
      );
      expect(id, greaterThan(0));

      await stations.upsertStation(
        source: 'radio_browser',
        stationUuid: 'abc',
        name: 'Station One Renamed',
        streamUrl: 'https://s1.stream',
        bitrate: 192,
      );
      final all = await stations.all();
      expect(all.length, 1);
      expect(all.single.name, 'Station One Renamed');
      expect(all.single.bitrate, 192);
    });

    test('recently played leaves out favorites and own stations', () async {
      Future<int> played(
        String uuid,
        int ms, {
        String source = 'radiko',
      }) async {
        final id = await stations.upsertStation(
          source: source,
          stationUuid: uuid,
          name: uuid,
        );
        await (db.update(db.stations)..where((s) => s.id.equals(id))).write(
          StationsCompanion(lastPlayedMs: Value(ms)),
        );
        return id;
      }

      await played('older', 1000);
      await played('newer', 2000);
      final fav = await played('fav', 3000);
      await stations.setFavorite(fav, true);
      await played('mine', 4000, source: 'custom');
      await stations.upsertStation(
        source: 'radiko',
        stationUuid: 'never',
        name: 'never',
      );

      final recent = await stations.watchRecentlyPlayed().first;
      expect(recent.map((s) => s.name), ['newer', 'older']);
    });

    test('favorites toggle + watch', () async {
      final id = await stations.upsertStation(
        source: 'radiko',
        stationUuid: 'JP1',
        name: 'Radiko J-Wave',
      );
      expect((await stations.favorites()).length, 0);
      await stations.toggleFavorite(id);
      expect((await stations.favorites()).single.id, id);
      await stations.setFavorite(id, false);
      expect(await stations.favorites(), isEmpty);
    });

    test('ICY title upsert', () async {
      final id = await stations.upsertStation(
        source: 'radio_browser',
        stationUuid: 'x',
        name: 'X',
      );
      await stations.setIcyTitle(id, 'Now Playing: Song');
      await stations.setIcyTitle(id, 'Now Playing: Song 2');
      final meta = await db.select(db.stationMeta).getSingle();
      expect(meta.icyTitle, 'Now Playing: Song 2');
    });
  });

  group('PodcastRepository', () {
    test('upsert podcast + episodes keep download state', () async {
      final pid = await podcasts.upsertPodcast(
        feedUrl: 'https://example.com/feed.xml',
        title: 'Show',
      );
      final n = await podcasts.upsertEpisodes(pid, [
        const EpisodeData(
          guid: 'g1',
          title: 'Ep 1',
          enclosureUrl: 'https://example.com/1.mp3',
        ),
      ]);
      expect(n, 1);

      // Simulate a completed download.
      final ep = (await podcasts.episodes(pid)).single;
      await podcasts.setDownloadStatus(
        ep.id,
        DownloadStatus.completed,
        localPath: '/podcasts/1.mp3',
      );

      // Re-fetch same episode: download state must survive.
      await podcasts.upsertEpisodes(pid, [
        const EpisodeData(
          guid: 'g1',
          title: 'Ep 1 (retitled)',
          enclosureUrl: 'https://example.com/1.mp3',
        ),
      ]);
      final again = (await podcasts.episodes(pid)).single;
      expect(again.downloadStatus, DownloadStatus.completed.name);
      expect(again.localPath, '/podcasts/1.mp3');
      expect(again.title, 'Ep 1'); // not overwritten

      final downloaded = await db.select(db.episodes).get();
      expect(downloaded.length, 1);
    });

    test('position + completion', () async {
      final pid = await podcasts.upsertPodcast(feedUrl: 'https://f');
      await podcasts.upsertEpisodes(pid, [
        const EpisodeData(guid: 'g', title: 'E', enclosureUrl: 'u'),
      ]);
      final ep = (await podcasts.episodes(pid)).single;
      await podcasts.setPosition(ep.id, 60000);
      var e = await podcasts.episodeById(ep.id);
      expect(e!.positionMs, 60000);
      expect(e.completed, isFalse);
      await podcasts.setPosition(ep.id, 120000, completed: true);
      e = await podcasts.episodeById(ep.id);
      expect(e!.completed, isTrue);
    });

    test('new episodes: unplayed, followed shows only, newest first',
        () async {
      final followed = await podcasts.upsertPodcast(feedUrl: 'https://a');
      final preview = await podcasts.upsertPodcast(
        feedUrl: 'https://b',
        subscribe: false,
      );
      await podcasts.upsertEpisodes(followed, [
        const EpisodeData(
          guid: 'old',
          title: 'Old',
          enclosureUrl: 'u',
          publishMs: 1000,
        ),
        const EpisodeData(
          guid: 'new',
          title: 'New',
          enclosureUrl: 'u',
          publishMs: 2000,
        ),
        const EpisodeData(
          guid: 'played',
          title: 'Played',
          enclosureUrl: 'u',
          publishMs: 3000,
        ),
      ]);
      await podcasts.upsertEpisodes(preview, [
        const EpisodeData(guid: 'p', title: 'Preview', enclosureUrl: 'u'),
      ]);
      final played = (await podcasts.episodes(
        followed,
      )).firstWhere((e) => e.guid == 'played');
      await podcasts.setPosition(played.id, 0, completed: true);

      final list = await podcasts.watchNewEpisodes().first;
      expect(list.map((e) => e.title), ['New', 'Old']);
    });

    test('marking played or unplayed starts the episode over', () async {
      final pid = await podcasts.upsertPodcast(feedUrl: 'https://f3');
      await podcasts.upsertEpisodes(pid, [
        const EpisodeData(guid: 'g', title: 'E', enclosureUrl: 'u'),
      ]);
      final ep = (await podcasts.episodes(pid)).single;
      await podcasts.setPosition(ep.id, 90000);
      await db
          .into(db.playbackPositions)
          .insert(
            PlaybackPositionsCompanion.insert(
              key: 'episode:${ep.id}',
              positionMs: const Value(90000),
            ),
          );

      await podcasts.setPlayed(ep.id, true);

      final e = await podcasts.episodeById(ep.id);
      expect(e!.completed, isTrue);
      expect(e.positionMs, 0);
      expect(await db.select(db.playbackPositions).get(), isEmpty);
    });

    test('delete podcast cascades episodes', () async {
      final pid = await podcasts.upsertPodcast(feedUrl: 'https://f2');
      await podcasts.upsertEpisodes(pid, [
        const EpisodeData(guid: 'g', title: 'E', enclosureUrl: 'u'),
      ]);
      await podcasts.deletePodcast(pid);
      expect(await db.select(db.episodes).get(), isEmpty);
    });
  });

  group('RecordingRepository', () {
    test('start/stop lifecycle with real file', () async {
      final dir = await Directory.systemTemp.createTemp('rec_test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/Station_2026-01-01_10-00-00.mp3');
      await file.writeAsBytes(List.filled(2048, 7));

      final id = await recordings.startRecording(
        source: 'radio_browser',
        stationName: 'Station',
        streamUrl: 'https://s',
        filePath: file.path,
      );
      var rec = await recordings.byId(id);
      expect(rec!.status, RecordingRepository.statusRecording);

      await recordings.stopRecording(id);
      rec = await recordings.byId(id);
      expect(rec!.status, RecordingRepository.statusCompleted);
      expect(rec.sizeBytes, 2048);
      expect(rec.durationMs, isNotNull);

      await recordings.delete(id);
      expect(await recordings.all(), isEmpty);
      expect(file.existsSync(), isFalse);
    });

    test('stop with missing file marks failed', () async {
      final id = await recordings.startRecording(
        source: 'radiko',
        stationName: 'S',
        streamUrl: 'https://s',
        filePath: '/tmp/does-not-exist-xyz.mp3',
      );
      await recordings.stopRecording(id);
      final rec = await recordings.byId(id);
      expect(rec!.status, RecordingRepository.statusFailed);
    });
  });
}
