/// The browse tree that cars see: Android Auto (through audio_service's
/// MediaBrowserService) and CarPlay (through `CarPlayBridge`) both ask this
/// one class, so the two car UIs always show the same things and play them
/// the same way as the phone UI.
///
/// ```
/// root
/// ├── stations          Favorite stations (+ your own streams)
/// ├── recent-stations   Recently played stations
/// ├── playlists         Playlists → playlist:<id> → songs
/// ├── podcasts          Followed shows → show:<id> → episodes
/// └── songs             Shuffle all + the newest 200 songs
/// recent                What played last (system "resume" card)
/// ```
///
/// Playable ids are `<parent>|<key>` (e.g. `playlist:3|track:/sdcard/a.mp3`),
/// so playing one item queues the list it was picked from — Next / Previous
/// in the car walk that list, like on the phone.
library;

import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:path/path.dart' as p;
import 'package:rxdart/rxdart.dart';

import '../db/app_database.dart';
import '../repositories/podcast_repository.dart';
import '../repositories/station_repository.dart';
import '../repositories/track_repository.dart';
import 'playback_source.dart';
import 'playback_source_resolver.dart';

class MediaLibrary {
  MediaLibrary({
    required this.tracks,
    required this.stations,
    required this.podcasts,
    required this.resolver,
    this.artUri,
  });

  final TrackRepository tracks;
  final StationRepository stations;
  final PodcastRepository podcasts;
  final PlaybackSourceResolver resolver;

  /// Turns stored artwork (file path, Radiko logo path, URL) into a URI.
  final Uri? Function(String? raw)? artUri;

  static const root = AudioService.browsableRootId;
  static const recent = AudioService.recentRootId;
  static const favorites = 'stations';
  static const recentStations = 'recent-stations';
  static const playlistsId = 'playlists';
  static const podcastsId = 'podcasts';
  static const songs = 'songs';
  static const shuffleAll = 'shuffle';

  /// Songs listed under "Songs" (cars page long lists poorly).
  static const songLimit = 200;

  /// Episodes listed per show.
  static const episodeLimit = 50;

  /// Android Auto content-style hints (list = 1, grid = 2).
  static const _browsableHint = 'android.media.browse.CONTENT_STYLE_BROWSABLE_HINT';
  static const _playableHint = 'android.media.browse.CONTENT_STYLE_PLAYABLE_HINT';

  static String playableId(String parent, String key) => '$parent|$key';

  // ------------------------------------------------------------ browsing

  Future<List<MediaItem>> children(String parentId) async {
    switch (parentId) {
      case root:
        return [
          _folder(favorites, 'Stations', grid: true),
          _folder(recentStations, 'Recently played'),
          _folder(playlistsId, 'Playlists'),
          _folder(podcastsId, 'Podcasts', grid: true),
          _folder(songs, 'Songs'),
        ];
      case recent:
        final r = await _persistedQueue();
        if (r == null) return const [];
        return [_playable(recent, r.sources[r.index])];
      case favorites:
        return [
          for (final s in await _favoriteSources())
            _playable(favorites, s),
        ];
      case recentStations:
        return [
          for (final s in await _recentStationSources())
            _playable(recentStations, s),
        ];
      case playlistsId:
        return [
          for (final pl in await tracks.playlists())
            _folder('playlist:${pl.id}', pl.name),
        ];
      case podcastsId:
        return [
          for (final show in await podcasts.subscriptions())
            _folder(
              'show:${show.id}',
              show.title ?? 'Podcast',
              subtitle: show.author,
              art: show.artworkUrl,
            ),
        ];
      case songs:
        final list = await _songSources();
        return [
          if (list.isNotEmpty)
            MediaItem(
              id: playableId(songs, shuffleAll),
              title: 'Shuffle all',
              playable: true,
            ),
          for (final s in list) _playable(songs, s),
        ];
    }
    final sources = await _sourcesFor(parentId);
    return [for (final s in sources) _playable(parentId, s)];
  }

  /// Fires when the children of a folder change (favorites, playlists,
  /// followed shows), so Android Auto refreshes an open list.
  ValueStream<Map<String, dynamic>> changes(String parentId) {
    final cached = _changes[parentId];
    if (cached != null) return cached;
    final subject = BehaviorSubject<Map<String, dynamic>>();
    final Stream<Object?>? source = switch (parentId) {
      favorites => stations.watchFavorites(),
      recentStations => stations.watchRecentlyPlayed(),
      playlistsId => tracks.watchPlaylists(),
      podcastsId => podcasts.watchSubscriptions(),
      _ when parentId.startsWith('playlist:') => tracks.watchPlaylistTracks(
        _id(parentId)!,
      ),
      _ when parentId.startsWith('show:') => podcasts.watchEpisodes(
        _id(parentId)!,
      ),
      _ => null,
    };
    // The first event is the current state: only later ones are changes.
    source?.skip(1).listen((_) => subject.add(const {}));
    return _changes[parentId] = subject;
  }

  final Map<String, BehaviorSubject<Map<String, dynamic>>> _changes = {};

  Future<MediaItem?> item(String mediaId) async {
    final (parent, key) = _split(mediaId);
    if (key == null) return null;
    for (final s in await _sourcesFor(parent)) {
      if (s.key == key) return _playable(parent, s);
    }
    return null;
  }

  /// Voice search ("play jazz radio on ProjectAudio"): stations, songs,
  /// shows' episodes, by title / artist.
  Future<List<MediaItem>> search(String query) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    bool hit(PlaybackSource s) =>
        s.title.toLowerCase().contains(q) ||
        (s.artist?.toLowerCase().contains(q) ?? false) ||
        (s.album?.toLowerCase().contains(q) ?? false);
    final stationsHit = (await _favoriteSources()).where(hit);
    final songsHit = [
      for (final t in await tracks.search(query)) _trackSource(t),
    ];
    return [
      for (final s in stationsHit) _playable(favorites, s),
      for (final s in songsHit.take(50)) _playable(songs, s),
    ];
  }

  // ------------------------------------------------------------ playing

  /// The queue to play for [mediaId] and where in it to start.
  Future<({List<PlaybackSource> queue, int index})?> resolvePlay(
    String mediaId,
  ) async {
    final (parent, key) = _split(mediaId);
    if (key == null) return null;
    if (parent == recent) {
      final r = await _persistedQueue();
      return r == null ? null : (queue: r.sources, index: r.index);
    }
    if (parent == songs && key == shuffleAll) {
      final all = [for (final t in await tracks.getAll()) _trackSource(t)]
        ..shuffle(Random());
      return all.isEmpty ? null : (queue: all, index: 0);
    }
    final list = await _sourcesFor(parent);
    final index = list.indexWhere((s) => s.key == key);
    if (index < 0) {
      // Not in that list any more (unfavorited meanwhile): play it alone.
      final one = await resolver.resolve(key);
      return one == null ? null : (queue: [one], index: 0);
    }
    return (queue: list, index: index);
  }

  // ------------------------------------------------------------ sources

  Future<List<PlaybackSource>> _sourcesFor(String parent) async {
    if (parent == favorites) return _favoriteSources();
    if (parent == recentStations) return _recentStationSources();
    if (parent == songs) return _songSources();
    final id = _id(parent);
    if (id == null) return const [];
    if (parent.startsWith('playlist:')) {
      return [for (final t in await tracks.playlistTracks(id)) _trackSource(t)];
    }
    if (parent.startsWith('show:')) {
      final show = await podcasts.byId(id);
      final eps = await podcasts.episodes(id);
      return [
        for (final e in eps.take(episodeLimit)) _episodeSource(e, show),
      ];
    }
    return const [];
  }

  Future<List<PlaybackSource>> _favoriteSources() async =>
      _stationSources(await stations.favorites());

  Future<List<PlaybackSource>> _recentStationSources() async =>
      _stationSources(await stations.watchRecentlyPlayed().first);

  /// Stations go through the resolver: Radiko needs a fresh proxy URL.
  Future<List<PlaybackSource>> _stationSources(List<Station> rows) async {
    final out = <PlaybackSource>[];
    for (final s in rows) {
      final src = await resolver.resolve('station:${s.id}');
      if (src != null) out.add(src);
    }
    return out;
  }

  Future<List<PlaybackSource>> _songSources() async {
    final all = await tracks.getAll()
      ..sort((a, b) => b.addedMs.compareTo(a.addedMs));
    return [for (final t in all.take(songLimit)) _trackSource(t)];
  }

  Future<({List<PlaybackSource> sources, int index})?> _persistedQueue() async {
    final saved = resolver.readPersistedKeys();
    if (saved.keys.isEmpty) return null;
    final index = saved.index.clamp(0, saved.keys.length - 1);
    final r = await resolver.resolveQueue(
      saved.keys,
      desiredKey: saved.keys[index],
    );
    if (r.sources.isEmpty) return null;
    return (sources: r.sources, index: r.index < 0 ? 0 : r.index);
  }

  static PlaybackSource _trackSource(Track t) => PlaybackSource(
    kind: PlaybackKind.track,
    key: 'track:${t.path}',
    uri: t.path,
    title: t.title ?? p.basenameWithoutExtension(t.path),
    artist: t.artist,
    album: t.album,
    artworkUri: t.coverPath,
    trackId: t.id,
  );

  static PlaybackSource _episodeSource(Episode e, Podcast? show) {
    final local = e.localPath;
    return PlaybackSource(
      kind: PlaybackKind.episode,
      key: 'episode:${e.id}',
      uri: (local != null && local.isNotEmpty) ? local : e.enclosureUrl,
      title: e.title,
      artist: show?.title ?? show?.author,
      album: show?.title,
      artworkUri: show?.artworkUrl,
      episodeId: e.id,
    );
  }

  // ------------------------------------------------------------ items

  MediaItem _folder(
    String id,
    String title, {
    String? subtitle,
    String? art,
    bool grid = false,
  }) => MediaItem(
    id: id,
    title: title,
    artist: subtitle,
    artUri: _art(art),
    playable: false,
    extras: grid ? const {_playableHint: 2, _browsableHint: 2} : null,
  );

  MediaItem _playable(String parent, PlaybackSource s) => MediaItem(
    id: playableId(parent, s.key),
    title: s.title,
    artist: s.artist,
    album: s.album,
    artUri: _art(s.artworkUri),
    playable: true,
    isLive: s.isLive,
    extras: {'kind': s.kind.name, 'live': s.isLive},
  );

  Uri? _art(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final custom = artUri;
    if (custom != null) return custom(raw);
    if (raw.contains('://')) return Uri.tryParse(raw);
    return Uri.file(raw);
  }

  static (String, String?) _split(String mediaId) {
    final i = mediaId.indexOf('|');
    return i < 0
        ? (mediaId, null)
        : (mediaId.substring(0, i), mediaId.substring(i + 1));
  }

  static int? _id(String parent) {
    final i = parent.indexOf(':');
    return i < 0 ? null : int.tryParse(parent.substring(i + 1));
  }
}
