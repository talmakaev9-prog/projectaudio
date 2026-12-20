/// Podcast discovery from Apple's public, keyless endpoints:
/// - charts: `rss.marketingtools.apple.com` top shows (ids, chart order);
/// - details: `itunes.apple.com/lookup` (feed URL, artwork, genres, counts;
///   with `entity=podcastEpisode`, the latest episodes for a preview);
/// - categories: iTunes Search with the category name, preferring shows
///   Apple files under that genre.
/// The chart country follows the device region (falls back to the US).
library;

import 'dart:async';
import 'dart:io' show SocketException;

import 'package:http/http.dart' as http;

import '../../../core/constants.dart';
import '../../../core/net/discovery_http.dart';
import 'podcast_service.dart';

/// Apple's top-level podcast genres.
class PodcastCategory {
  const PodcastCategory(this.name);
  final String name;

  static const all = [
    PodcastCategory('News'),
    PodcastCategory('Comedy'),
    PodcastCategory('True Crime'),
    PodcastCategory('Society & Culture'),
    PodcastCategory('Technology'),
    PodcastCategory('Business'),
    PodcastCategory('Science'),
    PodcastCategory('History'),
    PodcastCategory('Sports'),
    PodcastCategory('Health & Fitness'),
    PodcastCategory('Education'),
    PodcastCategory('Music'),
    PodcastCategory('Arts'),
    PodcastCategory('TV & Film'),
    PodcastCategory('Fiction'),
    PodcastCategory('Kids & Family'),
    PodcastCategory('Religion & Spirituality'),
    PodcastCategory('Leisure'),
  ];
}

/// An episode from Apple's index (enough to preview and play it).
class DirectoryEpisode {
  const DirectoryEpisode({
    required this.title,
    required this.audioUrl,
    this.publishedAt,
    this.duration,
    this.description,
  });

  final String title;
  final String audioUrl;
  final DateTime? publishedAt;
  final Duration? duration;
  final String? description;

  static DirectoryEpisode? fromItunes(Map<String, dynamic> j) {
    final url = j['episodeUrl'];
    final title = j['trackName'];
    if (j['wrapperType'] != 'podcastEpisode' ||
        url is! String ||
        url.isEmpty ||
        title is! String) {
      return null;
    }
    final ms = j['trackTimeMillis'];
    final date = j['releaseDate'];
    final desc = j['shortDescription'] ?? j['description'];
    return DirectoryEpisode(
      title: title,
      // Cleartext is off: http enclosures are tried over https.
      audioUrl: url.startsWith('http://') ? 'https://${url.substring(7)}' : url,
      publishedAt: date is String ? DateTime.tryParse(date)?.toLocal() : null,
      duration: ms is int && ms > 0 ? Duration(milliseconds: ms) : null,
      description: desc is String ? desc : null,
    );
  }
}

/// Puts shows Apple lists under [category] first; keeps the rest after
/// them so a thin genre match still fills the page.
List<PodcastSearchResult> preferGenre(
  List<PodcastSearchResult> results,
  String category,
) {
  bool inGenre(PodcastSearchResult r) =>
      r.genre == category || r.genres.contains(category);
  return [...results.where(inGenre), ...results.where((r) => !inGenre(r))];
}

/// Orders [shows] like the chart's [ids] (lookup answers in any order).
List<PodcastSearchResult> inChartOrder(
  List<int> ids,
  List<PodcastSearchResult> shows,
) {
  final byId = {
    for (final s in shows)
      if (s.collectionId != null) s.collectionId!: s,
  };
  return [
    for (final id in ids)
      if (byId[id] != null) byId[id]!,
  ];
}

class PodcastDirectory {
  PodcastDirectory({
    http.Client? client,
    String country = 'us',
    this._priority,
  }) : _http = client ?? createDiscoveryClient(),
       country = country.toLowerCase();

  final http.Client _http;
  final NetworkPriority? _priority;

  /// Two-letter store region for charts and search.
  final String country;

  static const _chartsBase = 'https://rss.marketingtools.apple.com/api/v2';
  static const _lookupUrl = 'https://itunes.apple.com/lookup';

  Future<Object?> _getJson(Uri uri, {bool notFoundIsEmpty = false}) async {
    final http.Response res;
    try {
      res = await _get(uri);
    } on TimeoutException {
      throw const PodcastException(
        'The podcast directory took too long — try again',
      );
    } catch (_) {
      throw const PodcastException('Network error — check your connection');
    }
    if (res.statusCode == 404 && notFoundIsEmpty) return null;
    if (res.statusCode != 200) {
      throw PodcastException(
        'The podcast directory answered HTTP ${res.statusCode}',
      );
    }
    return decodeJsonOffThread(res.bodyBytes);
  }

  /// One retry after a short pause for transient failures (timeouts,
  /// dropped connections), which are common while a download saturates
  /// the connection.
  Future<http.Response> _get(Uri uri) {
    Future<http.Response> once() =>
        _http.get(uri).timeout(AppConstants.requestTimeout);
    Future<http.Response> attempt() async {
      try {
        return await once();
      } on TimeoutException {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        return once();
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        return once();
      }
    }

    final priority = _priority;
    return priority == null ? attempt() : priority.run(attempt);
  }

  List<Map<String, dynamic>> _results(Object? body) {
    final list = body is Map ? body['results'] : null;
    return list is List
        ? [
            for (final r in list)
              if (r is Map<String, dynamic>) r,
          ]
        : const [];
  }

  /// Most popular shows right now in [country] (the US chart when the
  /// region has none).
  Future<List<PodcastSearchResult>> top({int limit = 50}) async {
    Future<List<int>> chart(String cc) async {
      final body = await _getJson(
        Uri.parse('$_chartsBase/$cc/podcasts/top/$limit/podcasts.json'),
        notFoundIsEmpty: true,
      );
      final feed = body is Map ? body['feed'] : null;
      final results = feed is Map ? feed['results'] : null;
      if (results is! List) return const [];
      return [
        for (final r in results)
          if (r is Map && int.tryParse('${r['id']}') != null)
            int.parse('${r['id']}'),
      ];
    }

    var ids = await chart(country);
    if (ids.isEmpty && country != 'us') ids = await chart('us');
    if (ids.isEmpty) return const [];
    final body = await _getJson(
      Uri.parse(_lookupUrl).replace(
        queryParameters: {
          'id': ids.join(','),
          'entity': 'podcast',
          'country': country,
        },
      ),
    );
    final shows = [
      for (final r in _results(body)) ?PodcastSearchResult.fromItunes(r),
    ];
    return inChartOrder(ids, shows);
  }

  /// Shows for one category.
  Future<List<PodcastSearchResult>> category(PodcastCategory c) async {
    final body = await _getJson(
      Uri.parse(AppConstants.podcastSearchUrl).replace(
        queryParameters: {
          'media': 'podcast',
          'entity': 'podcast',
          'limit': '50',
          'country': country,
          'term': c.name,
        },
      ),
    );
    final shows = [
      for (final r in _results(body)) ?PodcastSearchResult.fromItunes(r),
    ];
    return preferGenre(shows, c.name);
  }

  /// The latest episodes of a show (newest first) for a quick preview.
  Future<List<DirectoryEpisode>> latestEpisodes(
    int collectionId, {
    int limit = 5,
  }) async {
    final body = await _getJson(
      Uri.parse(_lookupUrl).replace(
        queryParameters: {
          'id': '$collectionId',
          'entity': 'podcastEpisode',
          'limit': '$limit',
          'country': country,
        },
      ),
    );
    final eps =
        [for (final r in _results(body)) ?DirectoryEpisode.fromItunes(r)]..sort(
          (a, b) => (b.publishedAt ?? DateTime(0)).compareTo(
            a.publishedAt ?? DateTime(0),
          ),
        );
    return eps;
  }

  void close() => _http.close();
}
