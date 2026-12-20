/// Podcasts, episodes, subscriptions and download state.
library;

import 'package:drift/drift.dart';

import '../db/app_database.dart';

class PodcastRepository {
  PodcastRepository(this._db);
  final AppDatabase _db;

  // ------------------------------------------------------------ shows

  /// Insert or update a show keyed by feed URL. Returns id.
  Future<int> upsertPodcast({
    required String feedUrl,
    String? title,
    String? author,
    String? artworkUrl,
    String? description,
    String? categories,
    bool subscribe = true,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = await (_db.select(
      _db.podcasts,
    )..where((p) => p.feedUrl.equals(feedUrl))).getSingleOrNull();
    if (existing != null) {
      await (_db.update(
        _db.podcasts,
      )..where((p) => p.id.equals(existing.id))).write(
        PodcastsCompanion(
          title: Value(title ?? existing.title),
          author: Value(author ?? existing.author),
          artworkUrl: Value(artworkUrl ?? existing.artworkUrl),
          description: Value(description ?? existing.description),
          categories: Value(categories ?? existing.categories),
          subscribedMs: subscribe && existing.subscribedMs == 0
              ? Value(now)
              : const Value.absent(),
        ),
      );
      return existing.id;
    }
    return _db
        .into(_db.podcasts)
        .insert(
          PodcastsCompanion.insert(
            feedUrl: feedUrl,
            title: Value(title),
            author: Value(author),
            artworkUrl: Value(artworkUrl),
            description: Value(description),
            categories: Value(categories),
            // 0 = cached for preview only (opened from search, not followed).
            subscribedMs: Value(subscribe ? now : 0),
          ),
        );
  }

  Stream<List<Podcast>> watchSubscriptions() =>
      (_db.select(_db.podcasts)
            ..where((p) => p.subscribedMs.isBiggerThanValue(0))
            ..orderBy([(p) => OrderingTerm.asc(p.title)]))
          .watch();

  Future<List<Podcast>> subscriptions() =>
      (_db.select(_db.podcasts)
            ..where((p) => p.subscribedMs.isBiggerThanValue(0))
            ..orderBy([(p) => OrderingTerm.asc(p.title)]))
          .get();

  Future<Podcast?> byId(int id) => (_db.select(
    _db.podcasts,
  )..where((p) => p.id.equals(id))).getSingleOrNull();

  Future<Podcast?> byFeedUrl(String feedUrl) => (_db.select(
    _db.podcasts,
  )..where((p) => p.feedUrl.equals(feedUrl))).getSingleOrNull();

  Stream<Podcast?> watchPodcast(int id) => (_db.select(
    _db.podcasts,
  )..where((p) => p.id.equals(id))).watchSingleOrNull();

  Future<void> setSubscribed(int podcastId, bool subscribed) =>
      (_db.update(_db.podcasts)..where((p) => p.id.equals(podcastId))).write(
        PodcastsCompanion(
          subscribedMs: Value(
            subscribed ? DateTime.now().millisecondsSinceEpoch : 0,
          ),
        ),
      );

  /// A downloaded episode file was deleted or moved by the file manager.
  Future<void> syncEpisodeFiles(Map<String, String?> pathChanges) async {
    for (final e in pathChanges.entries) {
      final newPath = e.value;
      await (_db.update(
        _db.episodes,
      )..where((x) => x.localPath.equals(e.key))).write(
        newPath == null
            ? EpisodesCompanion(
                localPath: const Value(null),
                downloadStatus: Value(DownloadStatus.queued.name),
                downloadedBytes: const Value(0),
              )
            : EpisodesCompanion(localPath: Value(newPath)),
      );
    }
  }

  Future<void> deletePodcast(int podcastId) async {
    await (_db.delete(
      _db.episodes,
    )..where((e) => e.podcastId.equals(podcastId))).go();
    await (_db.delete(_db.podcasts)..where((p) => p.id.equals(podcastId))).go();
  }

  // ------------------------------------------------------------ episodes

  /// Insert episodes for a show, keyed by (podcastId, guid). Existing rows
  /// keep their download state and resume position. Returns inserted count.
  Future<int> upsertEpisodes(int podcastId, List<EpisodeData> episodes) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existingGuids = {
      for (final e in await (_db.select(
        _db.episodes,
      )..where((e) => e.podcastId.equals(podcastId))).get())
        e.guid,
    };
    var inserted = 0;
    await _db.batch((batch) {
      for (final e in episodes) {
        if (existingGuids.contains(e.guid)) continue; // keep download state
        batch.insert(
          _db.episodes,
          EpisodesCompanion.insert(
            podcastId: podcastId,
            guid: e.guid,
            title: e.title,
            description: Value(e.description),
            enclosureUrl: e.enclosureUrl,
            publishMs: Value(e.publishMs),
            durationMs: Value(e.durationMs),
            addedMs: Value(now),
          ),
        );
        inserted++;
      }
    });
    return inserted;
  }

  Stream<List<Episode>> watchEpisodes(int podcastId) =>
      (_db.select(_db.episodes)
            ..where((e) => e.podcastId.equals(podcastId))
            ..orderBy([(e) => OrderingTerm.desc(e.publishMs)]))
          .watch();

  Future<List<Episode>> episodes(int podcastId) async {
    final rows = await (_db.select(
      _db.episodes,
    )..where((e) => e.podcastId.equals(podcastId))).get();
    rows.sort((a, b) => (b.publishMs ?? 0).compareTo(a.publishMs ?? 0));
    return rows;
  }

  /// Unplayed episodes of the shows you follow, newest first.
  Stream<List<Episode>> watchNewEpisodes({int limit = 100}) {
    final query =
        _db.select(_db.episodes).join([
            innerJoin(
              _db.podcasts,
              _db.podcasts.id.equalsExp(_db.episodes.podcastId),
            ),
          ])
          ..where(
            _db.podcasts.subscribedMs.isBiggerThanValue(0) &
                _db.episodes.completed.equals(false),
          )
          ..orderBy([OrderingTerm.desc(_db.episodes.publishMs)])
          ..limit(limit);
    return query.watch().map(
      (rows) => rows.map((r) => r.readTable(_db.episodes)).toList(),
    );
  }

  Stream<List<Episode>> watchDownloaded() =>
      (_db.select(_db.episodes)
            ..where(
              (e) => e.downloadStatus.equals(DownloadStatus.completed.name),
            )
            ..orderBy([(e) => OrderingTerm.asc(e.addedMs)]))
          .watch();

  Future<Episode?> episodeById(int id) => (_db.select(
    _db.episodes,
  )..where((e) => e.id.equals(id))).getSingleOrNull();

  // ------------------------------------------------------------ download state

  Future<void> setDownloadStatus(
    int episodeId,
    DownloadStatus status, {
    String? localPath,
    int downloadedBytes = 0,
    int? totalBytes,
    String? errorText,
  }) => (_db.update(_db.episodes)..where((e) => e.id.equals(episodeId))).write(
    EpisodesCompanion(
      downloadStatus: Value(status.name),
      localPath: Value(localPath),
      downloadedBytes: Value(downloadedBytes),
      totalBytes: Value(totalBytes),
      errorText: Value(errorText),
    ),
  );

  Future<void> updateDownloadProgress(int episodeId, int bytes, int? total) =>
      (_db.update(_db.episodes)..where((e) => e.id.equals(episodeId))).write(
        EpisodesCompanion(
          downloadedBytes: Value(bytes),
          totalBytes: Value(total),
        ),
      );

  Future<void> setPosition(int episodeId, int positionMs, {bool? completed}) {
    final companion = EpisodesCompanion(positionMs: Value(positionMs));
    if (completed != null) {
      return (_db.update(_db.episodes)..where((e) => e.id.equals(episodeId)))
          .write(companion.copyWith(completed: Value(completed)));
    }
    return (_db.update(
      _db.episodes,
    )..where((e) => e.id.equals(episodeId))).write(companion);
  }

  /// "Mark as played" / "Mark as unplayed": either way the episode starts
  /// from the beginning next time.
  Future<void> setPlayed(int episodeId, bool played) async {
    await setPosition(episodeId, 0, completed: played);
    await (_db.delete(
      _db.playbackPositions,
    )..where((p) => p.key.equals('episode:$episodeId'))).go();
  }

  Future<void> deleteEpisode(int episodeId, {String? filePath}) async {
    await (_db.delete(_db.episodes)..where((e) => e.id.equals(episodeId))).go();
  }

  /// Episodes with a queued/downloading status (for the download manager).
  Stream<List<Episode>> watchActiveDownloads() =>
      (_db.select(_db.episodes)
            ..where(
              (e) =>
                  e.downloadStatus.equals(DownloadStatus.queued.name) |
                  e.downloadStatus.equals(DownloadStatus.downloading.name) |
                  e.downloadStatus.equals(DownloadStatus.paused.name),
            )
            ..orderBy([(e) => OrderingTerm.asc(e.addedMs)]))
          .watch();
}

/// Parsed episode data handed to [PodcastRepository.upsertEpisodes].
class EpisodeData {
  const EpisodeData({
    required this.guid,
    required this.title,
    required this.enclosureUrl,
    this.description,
    this.publishMs,
    this.durationMs,
  });

  final String guid;
  final String title;
  final String enclosureUrl;
  final String? description;
  final int? publishMs;
  final int? durationMs;
}
