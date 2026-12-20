/// Podcast search (Apple's keyless iTunes Search API, which returns each
/// show's RSS feed URL) and feed fetching into the local database.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart' show XmlException;

import '../../../core/constants.dart';
import '../../../core/net/discovery_http.dart';
import '../../../data/repositories/podcast_repository.dart';
import 'feed_parser.dart';
import 'opml.dart';

class PodcastSearchResult {
  const PodcastSearchResult({
    required this.title,
    required this.feedUrl,
    this.author,
    this.artworkUrl,
    this.genre,
    this.genres = const [],
    this.episodeCount,
    this.collectionId,
  });

  final String title;
  final String feedUrl;
  final String? author;
  final String? artworkUrl;
  final String? genre;

  /// Every Apple genre the show is listed under (e.g. Comedy, Podcasts).
  final List<String> genres;
  final int? episodeCount;

  /// Apple's id: used to preview the latest episodes without the feed.
  final int? collectionId;

  static PodcastSearchResult? fromItunes(Map<String, dynamic> j) {
    final feed = j['feedUrl'];
    if (feed is! String || feed.isEmpty) return null;
    String? s(String k) =>
        j[k] is String && (j[k] as String).isNotEmpty ? j[k] as String : null;
    final genres = j['genres'];
    return PodcastSearchResult(
      title: s('collectionName') ?? s('trackName') ?? feed,
      feedUrl: feed,
      author: s('artistName'),
      artworkUrl: s('artworkUrl600') ?? s('artworkUrl100'),
      genre: s('primaryGenreName'),
      genres: genres is List
          ? [
              for (final g in genres)
                if (g is String) g,
            ]
          : const [],
      episodeCount: j['trackCount'] is int ? j['trackCount'] as int : null,
      collectionId: j['collectionId'] is int ? j['collectionId'] as int : null,
    );
  }
}

class PodcastException implements Exception {
  const PodcastException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Big feeds (thousands of episodes, several MB) parse on a background
/// isolate instead of freezing the UI.
///
/// Top-level on purpose: a closure created inside a [PodcastService] method
/// shares that method's context, which holds `this` (and through it the
/// database), and the isolate message would fail with "Illegal argument in
/// isolate message". Here the closure can only capture [bytes].
Future<ParsedFeed> _parseFeedOffThread(Uint8List bytes) =>
    Isolate.run(() => parseFeed(utf8.decode(bytes, allowMalformed: true)));

class PodcastService {
  PodcastService(
    this._repo, {
    http.Client? client,
    this._priority,
  }) : _http = client ?? createDiscoveryClient();

  final PodcastRepository _repo;
  final http.Client _http;
  final NetworkPriority? _priority;

  /// Runs a user-facing request through [NetworkPriority] (downloads wait).
  Future<T> _foreground<T>(Future<T> Function() request) {
    final priority = _priority;
    return priority == null ? request() : priority.run(request);
  }

  static const _feedTimeout = Duration(seconds: 20);

  Future<List<PodcastSearchResult>> search(String term) async {
    final uri = Uri.parse(AppConstants.podcastSearchUrl).replace(
      queryParameters: {
        'media': 'podcast',
        'entity': 'podcast',
        'limit': '50',
        'term': term,
      },
    );
    final http.Response res;
    try {
      res = await _foreground(
        () => _http.get(uri).timeout(AppConstants.requestTimeout),
      );
    } on TimeoutException {
      throw const PodcastException('Search timed out — try again');
    } catch (_) {
      throw const PodcastException('Network error — check your connection');
    }
    if (res.statusCode != 200) {
      throw PodcastException('Search failed (HTTP ${res.statusCode})');
    }
    final body = await decodeJsonOffThread(res.bodyBytes);
    final results = body is Map ? body['results'] : null;
    if (results is! List) return const [];
    return [
      for (final r in results)
        if (r is Map<String, dynamic>) ?PodcastSearchResult.fromItunes(r),
    ];
  }

  Future<ParsedFeed> fetchFeed(String feedUrl) async {
    final uri = Uri.tryParse(feedUrl.trim());
    if (uri == null || !(uri.isScheme('https') || uri.isScheme('http'))) {
      throw const PodcastException('That is not a valid feed URL');
    }
    // No cleartext traffic is allowed: try the https form of http feeds.
    final secure = uri.isScheme('http') ? uri.replace(scheme: 'https') : uri;
    final http.Response res;
    try {
      res = await _foreground(
        () => _http
            .get(
              secure,
              headers: const {
                'User-Agent': 'ProjectAudio/1.0 (podcast app)',
                'Accept': 'application/rss+xml, application/xml, text/xml, */*',
              },
            )
            .timeout(_feedTimeout),
      );
    } on TimeoutException {
      throw const PodcastException('The feed took too long to load');
    } catch (_) {
      throw const PodcastException('Could not reach the feed');
    }
    if (res.statusCode != 200) {
      throw PodcastException('Feed returned HTTP ${res.statusCode}');
    }
    try {
      return await _parseFeedOffThread(res.bodyBytes);
    } on FeedParseException catch (e) {
      throw PodcastException('Could not read this feed: ${e.message}');
    }
  }

  /// Fetches [feedUrl] and stores the show + episodes. [subscribe] false
  /// caches it for preview without adding it to the library.
  Future<int> openShow(String feedUrl, {bool subscribe = false}) async {
    final feed = await fetchFeed(feedUrl);
    final id = await _repo.upsertPodcast(
      feedUrl: feedUrl,
      title: feed.title,
      author: feed.author,
      artworkUrl: feed.artworkUrl,
      description: feed.description,
      categories: feed.categories.isEmpty ? null : feed.categories.join(', '),
      subscribe: subscribe,
    );
    await _repo.upsertEpisodes(id, feed.episodes);
    return id;
  }

  /// Re-fetches a saved show (new episodes keep old download state).
  Future<int> refresh(int podcastId) async {
    final show = await _repo.byId(podcastId);
    if (show == null) return 0;
    final feed = await fetchFeed(show.feedUrl);
    await _repo.upsertPodcast(
      feedUrl: show.feedUrl,
      title: feed.title,
      author: feed.author,
      artworkUrl: feed.artworkUrl,
      description: feed.description,
      categories: feed.categories.isEmpty ? null : feed.categories.join(', '),
      subscribe: false,
    );
    return _repo.upsertEpisodes(podcastId, feed.episodes);
  }

  /// Re-fetches every followed show at once. A show that can't be fetched
  /// is counted in `failed` and doesn't stop the others.
  Future<({int added, int failed})> refreshAll() async {
    final results = await Future.wait([
      for (final show in await _repo.subscriptions())
        refresh(show.id).then<int?>((n) => n, onError: (Object _) => null),
    ]);
    return (
      added: results.whereType<int>().fold(0, (a, b) => a + b),
      failed: results.where((n) => n == null).length,
    );
  }

  /// The shows you follow as an OPML document.
  Future<String> exportOpml() async => buildOpml([
    for (final s in await _repo.subscriptions())
      OpmlFeed(feedUrl: s.feedUrl, title: s.title),
  ]);

  /// Follows every feed in [opml], six fetches at a time. Shows you already
  /// follow are skipped.
  Future<({int added, int failed})> importOpml(String opml) async {
    final List<OpmlFeed> feeds;
    try {
      feeds = parseOpml(opml);
    } on XmlException {
      throw const PodcastException("This isn't an OPML file");
    }
    final followed = {for (final s in await _repo.subscriptions()) s.feedUrl};
    final urls = [
      for (final f in feeds)
        if (!followed.contains(f.feedUrl)) f.feedUrl,
    ];
    var added = 0;
    var failed = 0;
    for (var i = 0; i < urls.length; i += 6) {
      final ok = await Future.wait([
        for (final url in urls.skip(i).take(6))
          openShow(
            url,
            subscribe: true,
          ).then((_) => true, onError: (Object _) => false),
      ]);
      added += ok.where((x) => x).length;
      failed += ok.where((x) => !x).length;
    }
    return (added: added, failed: failed);
  }

  /// [importOpml] for an OPML file at a link (an export link, a file in
  /// cloud storage shared as a link).
  Future<({int added, int failed})> importOpmlFromUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.isScheme('https') || uri.isScheme('http'))) {
      throw const PodcastException('That is not a valid link');
    }
    final secure = uri.isScheme('http') ? uri.replace(scheme: 'https') : uri;
    final http.Response res;
    try {
      res = await _http.get(secure).timeout(_feedTimeout);
    } on TimeoutException {
      throw const PodcastException('The file took too long to load');
    } catch (_) {
      throw const PodcastException('Could not reach that link');
    }
    if (res.statusCode != 200) {
      throw PodcastException('The link returned HTTP ${res.statusCode}');
    }
    return importOpml(utf8.decode(res.bodyBytes, allowMalformed: true));
  }

  void close() => _http.close();
}
