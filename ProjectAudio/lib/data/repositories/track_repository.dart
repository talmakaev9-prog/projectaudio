/// Track library: scanning, CRUD, browsing queries, play-count updates.
library;

import 'dart:io';

import 'package:drift/drift.dart';

import '../db/app_database.dart';

class TrackRepository {
  TrackRepository(this._db);
  final AppDatabase _db;

  // ------------------------------------------------------------ scanning

  /// Inserts (or refreshes) tracks for the given file paths. Returns the
  /// number of rows inserted or updated. [metadata] is keyed by path.
  Future<int> upsertTracks(
    List<String> paths, {
    Map<String, TrackMetadata>? metadata,
  }) async {
    if (paths.isEmpty) return 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    var count = 0;
    await _db.batch((batch) {
      for (final path in paths) {
        final stat = File(path).statSync();
        final meta = metadata?[path];
        // Upsert keyed by the unique `path` column so re-scans keep ids,
        // play counts and playlist membership.
        batch.insert(
          _db.tracks,
          TracksCompanion.insert(
            path: path,
            title: Value(meta?.title),
            artist: Value(meta?.artist),
            album: Value(meta?.album),
            genre: Value(meta?.genre),
            trackNumber: Value(meta?.trackNumber),
            discNumber: Value(meta?.discNumber),
            year: Value(meta?.year),
            durationMs: Value(meta?.durationMs),
            coverPath: Value(meta?.coverPath),
            sizeBytes: Value(stat.size),
            dateModifiedMs: Value(stat.modified.millisecondsSinceEpoch),
            addedMs: Value(now),
          ),
          onConflict: DoUpdate(
            (_) => TracksCompanion(
              title: Value(meta?.title),
              artist: Value(meta?.artist),
              album: Value(meta?.album),
              genre: Value(meta?.genre),
              trackNumber: Value(meta?.trackNumber),
              discNumber: Value(meta?.discNumber),
              year: Value(meta?.year),
              durationMs: Value(meta?.durationMs),
              coverPath: Value(meta?.coverPath),
              sizeBytes: Value(stat.size),
              dateModifiedMs: Value(stat.modified.millisecondsSinceEpoch),
            ),
            target: [_db.tracks.path],
          ),
        );
        count++;
      }
    });
    return count;
  }

  /// Removes rows whose file no longer exists on disk. Returns removed ids.
  Future<List<int>> pruneMissing() async {
    final all = await _db.select(_db.tracks).get();
    final missing = <int>[];
    for (final t in all) {
      if (!File(t.path).existsSync()) missing.add(t.id);
    }
    if (missing.isNotEmpty) {
      await (_db.delete(
        _db.playlistItems,
      )..where((i) => i.trackId.isIn(missing))).go();
      await (_db.delete(_db.tracks)..where((t) => t.id.isIn(missing))).go();
    }
    return missing;
  }

  // ------------------------------------------------------------ queries

  Stream<List<Track>> watchAll() =>
      (_db.select(_db.tracks)..orderBy([
            (t) => OrderingTerm.asc(t.album),
            (t) => OrderingTerm.asc(t.title),
          ]))
          .watch();

  Future<List<Track>> getAll() =>
      (_db.select(_db.tracks)..orderBy([
            (t) => OrderingTerm.asc(t.album),
            (t) => OrderingTerm.asc(t.title),
          ]))
          .get();

  Stream<List<Track>> watchByAlbum(String album) =>
      (_db.select(_db.tracks)
            ..where((t) => t.album.equals(album))
            ..orderBy([
              (t) => OrderingTerm.asc(t.trackNumber),
              (t) => OrderingTerm.asc(t.title),
            ]))
          .watch();

  Stream<List<Track>> watchByArtist(String artist) =>
      (_db.select(_db.tracks)
            ..where((t) => t.artist.equals(artist))
            ..orderBy([
              (t) => OrderingTerm.asc(t.album),
              (t) => OrderingTerm.asc(t.trackNumber),
            ]))
          .watch();

  Future<List<Track>> search(String query) {
    final q = '%${query.toLowerCase()}%';
    return (_db.select(_db.tracks)..where(
          (t) =>
              t.title.lower().like(q) |
              t.artist.lower().like(q) |
              t.album.lower().like(q) |
              t.path.lower().like(q),
        ))
        .get();
  }

  /// Distinct (album, album-art) pairs for the Albums view.
  Future<List<({String album, String? coverPath})>> albums() async {
    final rows =
        await (_db.select(_db.tracks)
              ..where((t) => t.album.isNotNull())
              ..orderBy([(t) => OrderingTerm.asc(t.album)]))
            .get();
    final seen = <String, ({String album, String? coverPath})>{};
    for (final r in rows) {
      seen.putIfAbsent(
        r.album!,
        () => (album: r.album!, coverPath: r.coverPath),
      );
    }
    return seen.values.toList();
  }

  /// Distinct artist names for the Artists view.
  Future<List<String>> artists() async {
    final rows =
        await (_db.select(_db.tracks)
              ..where((t) => t.artist.isNotNull())
              ..orderBy([(t) => OrderingTerm.asc(t.artist)]))
            .get();
    return {for (final r in rows) r.artist!}.toList();
  }

  Future<Track?> byId(int id) =>
      (_db.select(_db.tracks)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<Track?> byPath(String path) => (_db.select(
    _db.tracks,
  )..where((t) => t.path.equals(path))).getSingleOrNull();

  // ------------------------------------------------------------ mutations

  Future<void> recordPlay(int trackId) async {
    final row = await byId(trackId);
    if (row == null) return;
    await (_db.update(_db.tracks)..where((t) => t.id.equals(trackId))).write(
      TracksCompanion(
        playCount: Value(row.playCount + 1),
        lastPlayedMs: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  /// Called after a file was moved/renamed outside the DB.
  Future<void> updatePath(int trackId, String newPath) =>
      (_db.update(_db.tracks)..where((t) => t.id.equals(trackId))).write(
        TracksCompanion(path: Value(newPath)),
      );

  Future<void> deleteById(int trackId) async {
    await (_db.delete(
      _db.playlistItems,
    )..where((i) => i.trackId.equals(trackId))).go();
    await (_db.delete(_db.tracks)..where((t) => t.id.equals(trackId))).go();
  }

  Future<void> deleteByPath(String path) =>
      (_db.delete(_db.tracks)..where((t) => t.path.equals(path))).go();

  /// Sync after file-manager operations: drop rows for paths that vanished,
  /// update rows whose path changed. Returns (deleted, updated).
  Future<({int deleted, int updated})> syncPaths(
    Map<String, String?> pathChanges, // old path -> new path or null (gone)
  ) async {
    var deleted = 0, updated = 0;
    for (final entry in pathChanges.entries) {
      final row = await byPath(entry.key);
      if (row == null) continue;
      final newPaths = entry.value;
      if (newPaths == null) {
        await deleteById(row.id);
        deleted++;
      } else {
        await updatePath(row.id, newPaths);
        updated++;
      }
    }
    return (deleted: deleted, updated: updated);
  }

  // ------------------------------------------------------------ playlists

  Future<int> createPlaylist(String name) => _db
      .into(_db.playlists)
      .insert(
        PlaylistsCompanion.insert(
          name: name,
          createdMs: Value(DateTime.now().millisecondsSinceEpoch),
        ),
      );

  Stream<List<Playlist>> watchPlaylists() => (_db.select(
    _db.playlists,
  )..orderBy([(t) => OrderingTerm.asc(t.name)])).watch();

  Future<List<Playlist>> playlists() => (_db.select(
    _db.playlists,
  )..orderBy([(t) => OrderingTerm.asc(t.name)])).get();

  /// Track ids in each playlist (for "already in it" marks).
  Future<Map<int, Set<int>>> playlistMembership() async {
    final out = <int, Set<int>>{};
    for (final i in await _db.select(_db.playlistItems).get()) {
      (out[i.playlistId] ??= <int>{}).add(i.trackId);
    }
    return out;
  }

  Future<void> addToPlaylist(int playlistId, int trackId) async {
    final existing =
        await (_db.select(_db.playlistItems)..where(
              (i) =>
                  i.playlistId.equals(playlistId) & i.trackId.equals(trackId),
            ))
            .getSingleOrNull();
    if (existing != null) return;
    final maxPos = await (_db.select(
      _db.playlistItems,
    )..where((i) => i.playlistId.equals(playlistId))).get();
    final pos = maxPos.fold<int>(-1, (m, i) => i.position > m ? i.position : m);
    await _db
        .into(_db.playlistItems)
        .insert(
          PlaylistItemsCompanion.insert(
            playlistId: playlistId,
            trackId: trackId,
            position: Value(pos + 1),
          ),
        );
  }

  Future<void> removeFromPlaylist(int playlistId, int trackId) =>
      (_db.delete(_db.playlistItems)..where(
            (i) => i.playlistId.equals(playlistId) & i.trackId.equals(trackId),
          ))
          .go();

  /// Tracks of a playlist ordered by position.
  Future<List<Track>> playlistTracks(int playlistId) async {
    final query =
        _db.select(_db.playlistItems).join([
            innerJoin(
              _db.tracks,
              _db.tracks.id.equalsExp(_db.playlistItems.trackId),
            ),
          ])
          ..where(_db.playlistItems.playlistId.equals(playlistId))
          ..orderBy([OrderingTerm.asc(_db.playlistItems.position)]);
    final rows = await query.get();
    return rows.map((r) => r.readTable(_db.tracks)).toList();
  }

  Future<void> reorderPlaylist(
    int playlistId,
    List<int> trackIdsInOrder,
  ) async {
    for (var i = 0; i < trackIdsInOrder.length; i++) {
      await (_db.update(_db.playlistItems)..where(
            (it) =>
                it.playlistId.equals(playlistId) &
                it.trackId.equals(trackIdsInOrder[i]),
          ))
          .write(PlaylistItemsCompanion(position: Value(i)));
    }
  }

  Future<void> deletePlaylist(int playlistId) async {
    await (_db.delete(
      _db.playlistItems,
    )..where((i) => i.playlistId.equals(playlistId))).go();
    await (_db.delete(
      _db.playlists,
    )..where((p) => p.id.equals(playlistId))).go();
  }

  Future<void> renamePlaylist(int playlistId, String name) =>
      (_db.update(_db.playlists)..where((p) => p.id.equals(playlistId))).write(
        PlaylistsCompanion(name: Value(name)),
      );

  /// Live view of a playlist's tracks, ordered by position.
  Stream<List<Track>> watchPlaylistTracks(int playlistId) {
    final query =
        _db.select(_db.playlistItems).join([
            innerJoin(
              _db.tracks,
              _db.tracks.id.equalsExp(_db.playlistItems.trackId),
            ),
          ])
          ..where(_db.playlistItems.playlistId.equals(playlistId))
          ..orderBy([OrderingTerm.asc(_db.playlistItems.position)]);
    return query.watch().map(
      (rows) => rows.map((r) => r.readTable(_db.tracks)).toList(),
    );
  }
}

/// Embedded-audio metadata extracted by the scanner.
class TrackMetadata {
  const TrackMetadata({
    this.title,
    this.artist,
    this.album,
    this.genre,
    this.trackNumber,
    this.discNumber,
    this.year,
    this.durationMs,
    this.coverPath,
  });

  final String? title;
  final String? artist;
  final String? album;
  final String? genre;
  final int? trackNumber;
  final int? discNumber;
  final int? year;
  final int? durationMs;
  final String? coverPath;

  TrackMetadata withCover(String? cover) => TrackMetadata(
    title: title,
    artist: artist,
    album: album,
    genre: genre,
    trackNumber: trackNumber,
    discNumber: discNumber,
    year: year,
    durationMs: durationMs,
    coverPath: cover,
  );
}
