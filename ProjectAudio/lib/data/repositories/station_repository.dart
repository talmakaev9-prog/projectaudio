/// Stations (Radio Browser + Radiko), favorites, ICY metadata cache.
library;

import 'package:drift/drift.dart';

import '../db/app_database.dart';

class StationRepository {
  StationRepository(this._db);
  final AppDatabase _db;

  /// Runs [action] in one transaction (bulk upserts when a whole station
  /// list is queued).
  Future<T> transaction<T>(Future<T> Function() action) =>
      _db.transaction(action);

  // ------------------------------------------------------------ upserts

  /// Insert or update a station keyed by (source, stationUuid). Returns id.
  Future<int> upsertStation({
    required String source,
    required String name,
    String? stationUuid,
    String? streamUrl,
    String? resolvedUrl,
    String? homepage,
    String? favicon,
    String? codec,
    int? bitrate,
    String? language,
    String? country,
    String? tags,
    int voteCount = 0,
    int clickCount = 0,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = stationUuid == null
        ? null
        : await (_db.select(_db.stations)..where(
                (s) =>
                    s.source.equals(source) & s.stationUuid.equals(stationUuid),
              ))
              .getSingleOrNull();

    if (existing != null) {
      await (_db.update(
        _db.stations,
      )..where((s) => s.id.equals(existing.id))).write(
        StationsCompanion(
          name: Value(name),
          streamUrl: Value(streamUrl ?? existing.streamUrl),
          resolvedUrl: Value(resolvedUrl ?? existing.resolvedUrl),
          homepage: Value(homepage ?? existing.homepage),
          favicon: Value(favicon ?? existing.favicon),
          codec: Value(codec ?? existing.codec),
          bitrate: Value(bitrate ?? existing.bitrate),
          language: Value(language ?? existing.language),
          country: Value(country ?? existing.country),
          tags: Value(tags ?? existing.tags),
          voteCount: Value(voteCount),
          clickCount: Value(clickCount),
        ),
      );
      return existing.id;
    }

    return _db
        .into(_db.stations)
        .insert(
          StationsCompanion.insert(
            source: source,
            stationUuid: Value(stationUuid),
            name: name,
            streamUrl: Value(streamUrl),
            resolvedUrl: Value(resolvedUrl),
            homepage: Value(homepage),
            favicon: Value(favicon),
            codec: Value(codec),
            bitrate: Value(bitrate),
            language: Value(language),
            country: Value(country),
            tags: Value(tags),
            voteCount: Value(voteCount),
            clickCount: Value(clickCount),
            addedMs: Value(now),
          ),
        );
  }

  // ------------------------------------------------------------ queries

  Stream<List<Station>> watchAll({String? source}) =>
      (_db.select(_db.stations)
            ..where(
              (s) => source == null
                  ? const Constant(true)
                  : s.source.equals(source),
            )
            ..orderBy([(s) => OrderingTerm.asc(s.name)]))
          .watch();

  Future<List<Station>> all({String? source}) =>
      (_db.select(_db.stations)
            ..where(
              (s) => source == null
                  ? const Constant(true)
                  : s.source.equals(source),
            )
            ..orderBy([(s) => OrderingTerm.asc(s.name)]))
          .get();

  Stream<List<Station>> watchFavorites() =>
      (_db.select(_db.stations)
            ..where((s) => s.favorite.equals(true))
            ..orderBy([(s) => OrderingTerm.asc(s.name)]))
          .watch();

  Future<List<Station>> favorites() =>
      (_db.select(_db.stations)
            ..where((s) => s.favorite.equals(true))
            ..orderBy([(s) => OrderingTerm.asc(s.name)]))
          .get();

  /// Stations you played lately that aren't favorites or your own,
  /// most recent first.
  Stream<List<Station>> watchRecentlyPlayed({int limit = 8}) =>
      (_db.select(_db.stations)
            ..where(
              (s) =>
                  s.lastPlayedMs.isNotNull() &
                  s.favorite.equals(false) &
                  s.source.equals('custom').not(),
            )
            ..orderBy([(s) => OrderingTerm.desc(s.lastPlayedMs)])
            ..limit(limit))
          .watch();

  Stream<List<Station>> watchByTag(String tag) {
    final q = '%${tag.toLowerCase()}%';
    return (_db.select(_db.stations)
          ..where((s) => s.tags.lower().like(q))
          ..orderBy([
            (s) => OrderingTerm.asc(s.voteCount),
            (s) => OrderingTerm.asc(s.name),
          ]))
        .watch();
  }

  Future<Station?> byId(int id) => (_db.select(
    _db.stations,
  )..where((s) => s.id.equals(id))).getSingleOrNull();

  // ------------------------------------------------------------ mutations

  Future<void> setFavorite(int stationId, bool favorite) =>
      (_db.update(_db.stations)..where((s) => s.id.equals(stationId))).write(
        StationsCompanion(favorite: Value(favorite)),
      );

  Future<void> toggleFavorite(int stationId) async {
    final s = await byId(stationId);
    if (s == null) return;
    await setFavorite(stationId, !s.favorite);
  }

  Future<void> markPlayed(int stationId) =>
      (_db.update(_db.stations)..where((s) => s.id.equals(stationId))).write(
        StationsCompanion(
          lastPlayedMs: Value(DateTime.now().millisecondsSinceEpoch),
        ),
      );

  Future<void> deleteById(int stationId) async {
    await (_db.delete(
      _db.stationMeta,
    )..where((m) => m.stationId.equals(stationId))).go();
    await (_db.delete(_db.stations)..where((s) => s.id.equals(stationId))).go();
  }

  // ------------------------------------------------------------ ICY meta

  Future<void> setIcyTitle(int stationId, String title) => _db
      .into(_db.stationMeta)
      .insert(
        StationMetaCompanion.insert(
          stationId: Value(stationId),
          icyTitle: title,
          updatedMs: Value(DateTime.now().millisecondsSinceEpoch),
        ),
        onConflict: DoUpdate(
          (_) => StationMetaCompanion(
            icyTitle: Value(title),
            updatedMs: Value(DateTime.now().millisecondsSinceEpoch),
          ),
        ),
      );

  Stream<StationMetaData?> watchIcyTitle(int stationId) => (_db.select(
    _db.stationMeta,
  )..where((m) => m.stationId.equals(stationId))).watchSingleOrNull();
}
