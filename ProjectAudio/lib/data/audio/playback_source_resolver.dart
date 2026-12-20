/// Resolves persisted playback-source keys back into [PlaybackSource]s.
///
/// Queue persistence stores only the stable keys (`track:/path`,
/// `station:12`, `episode:34`); on app start the queue is rebuilt by looking
/// each key up in the database. Keys whose row vanished (deleted track,
/// un-favorited station, removed episode) are dropped.
library;

import '../../core/services/prefs_service.dart';
import '../db/app_database.dart';
import 'playback_source.dart';

class PlaybackSourceResolver {
  PlaybackSourceResolver(
    this._db,
    this._prefs, {
    this.radikoLiveUrl,
    this.radikoArtworkUrl,
  });
  final AppDatabase _db;
  final PrefsService _prefs;

  /// Builds a fresh proxy playlist URL (with `?k=`) for a Radiko station id.
  /// Radiko URLs are never taken from the DB: the proxy wants a new playlist
  /// request on every play.
  final Uri Function(String stationId)? radikoLiveUrl;

  /// Turns a stored Radiko logo path into a full image URL.
  final Uri? Function(String? raw)? radikoArtworkUrl;

  /// The queue as persisted by the handler (keys + index).
  ({List<String> keys, int index}) readPersistedKeys() => (
    keys: _prefs.getStringList(PrefsService.kQueueKeys),
    index: _prefs.getInt(PrefsService.kQueueIndex, fallback: -1),
  );

  /// Resolves one key; returns null when the underlying row is gone.
  Future<PlaybackSource?> resolve(String key) async {
    final idx = key.indexOf(':');
    if (idx <= 0) return null;
    final kindName = key.substring(0, idx);
    final idPart = key.substring(idx + 1);

    switch (kindName) {
      case 'track':
        // Track keys are `track:<path>` (paths may contain ':').
        final path = idPart;
        final row = await (_db.select(
          _db.tracks,
        )..where((t) => t.path.equals(path))).getSingleOrNull();
        if (row == null) return null;
        return PlaybackSource(
          kind: PlaybackKind.track,
          key: key,
          uri: row.path,
          title: row.title ?? _fileName(row.path),
          artist: row.artist,
          album: row.album,
          artworkUri: row.coverPath,
          trackId: row.id,
        );

      case 'station':
        final id = int.tryParse(idPart);
        if (id == null) return null;
        final row = await (_db.select(
          _db.stations,
        )..where((s) => s.id.equals(id))).getSingleOrNull();
        if (row == null) return null;
        String? url;
        final radiko = row.source == 'radiko';
        if (radiko) {
          final stationId = row.stationUuid;
          if (stationId == null || radikoLiveUrl == null) return null;
          url = radikoLiveUrl!(stationId).toString();
        } else {
          url = row.resolvedUrl ?? row.streamUrl;
        }
        if (url == null || url.isEmpty) return null;
        final art = radiko
            ? (radikoArtworkUrl?.call(row.favicon)?.toString() ?? row.favicon)
            : row.favicon;
        // Same display data as a fresh play, so the live player (programme
        // on air, stream details) works after a cold start too.
        return PlaybackSource(
          kind: PlaybackKind.station,
          key: key,
          uri: url,
          title: row.name,
          artist: radiko ? 'Radiko' : row.country,
          artworkUri: art,
          stationId: row.id,
          isLive: true,
          extras: {
            'source': row.source,
            'stationName': row.name,
            if (radiko) ...{
              'radikoStationId': row.stationUuid,
              'stationLogo': art,
              'format': 'HLS · AAC',
            } else ...{
              'codec': row.codec,
              'bitrate': row.bitrate,
              'country': row.country,
              'homepage': row.homepage,
            },
          },
        );

      case 'episode':
        final id = int.tryParse(idPart);
        if (id == null) return null;
        final row = await (_db.select(
          _db.episodes,
        )..where((e) => e.id.equals(id))).getSingleOrNull();
        if (row == null) return null;
        // Prefer a downloaded local file for offline playback.
        final local = row.localPath;
        final uri = (local != null && local.isNotEmpty)
            ? local
            : row.enclosureUrl;
        return PlaybackSource(
          kind: PlaybackKind.episode,
          key: key,
          uri: uri,
          title: row.title,
          episodeId: row.id,
        );

      default:
        return null;
    }
  }

  /// Resolves many keys, dropping unresolvable ones. Returns the sources in
  /// queue order plus the new index of [desiredKey] (or -1).
  Future<({List<PlaybackSource> sources, int index})> resolveQueue(
    List<String> keys, {
    String? desiredKey,
  }) async {
    final sources = <PlaybackSource>[];
    for (final k in keys) {
      final src = await resolve(k);
      if (src != null) sources.add(src);
    }
    var index = -1;
    if (desiredKey != null) {
      index = sources.indexWhere((s) => s.key == desiredKey);
    }
    return (sources: sources, index: index);
  }

  static String _fileName(String path) => path.split('/').last;
}
