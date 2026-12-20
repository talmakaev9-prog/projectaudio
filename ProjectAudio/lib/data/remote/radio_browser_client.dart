/// Radio Browser API client with dynamic mirror discovery.
///
/// Mirrors are resolved at runtime (never a single hardcoded host): the
/// cached mirror is checked first, then the servers JSON list and the
/// official DNS names are probed *in parallel* and the first to answer wins.
/// The winner is cached in prefs, and a failed request moves to another
/// mirror (at most [RadioBrowserClient.maxMirrorsPerRequest]).
///
/// Before: mirrors were pinged one after another (8 s list + 6 s per ping),
/// and every request could re-run that up to six times, so a slow network
/// (for example during a YouTube download) turned one search into minutes
/// of waiting.
library;

import 'dart:async';

import 'package:http/http.dart' as http;

import '../../core/constants.dart';
import '../../core/net/discovery_http.dart';
import '../../core/services/prefs_service.dart';

/// One Radio Browser station (subset of the API fields we use).
class RadioBrowserStation {
  const RadioBrowserStation({
    required this.stationUuid,
    required this.name,
    this.urlResolved,
    this.homepage,
    this.favicon,
    this.codec,
    this.bitrate,
    this.language,
    this.country,
    this.tags,
    this.votes = 0,
    this.clickCount = 0,
  });

  final String stationUuid;
  final String name;
  final String? urlResolved;
  final String? homepage;
  final String? favicon;
  final String? codec;
  final int? bitrate;
  final String? language;
  final String? country;
  final String? tags;
  final int votes;
  final int clickCount;

  /// Best stream URL available.
  String? get bestUrl {
    final u = urlResolved;
    if (u != null && u.isNotEmpty) return u;
    return null;
  }

  factory RadioBrowserStation.fromJson(Map<String, dynamic> json) =>
      RadioBrowserStation(
        stationUuid: '${json['stationuuid']}',
        name: '${json['name'] ?? ''}',
        urlResolved: _str(json['url_resolved']),
        homepage: _str(json['homepage']),
        favicon: _str(json['favicon']),
        codec: _str(json['codec']),
        bitrate: _int(json['bitrate']),
        language: _str(json['language']),
        country: _str(json['country']),
        tags: _str(json['tags']),
        votes: _int(json['votes']) ?? 0,
        clickCount: _int(json['clickcount']) ?? 0,
      );

  static String? _str(Object? v) {
    if (v == null) return null;
    final s = '$v';
    return s.isEmpty ? null : s;
  }

  static int? _int(Object? v) => v == null ? null : int.tryParse('$v');
}

/// Search/sort parameters for [RadioBrowserClient.search] (names follow
/// the Radio Browser `/json/stations/search` API).
class RadioBrowserQuery {
  const RadioBrowserQuery({
    this.name,
    this.tag,
    this.country,
    this.countryCode,
    this.language,
    this.codec,
    this.bitrateMin,
    this.limit = 50,
    this.offset = 0,
    this.order = 'clickcount',
    this.reverse = true,
    this.httpsOnly = true,
  });

  final String? name;

  /// Genre / tag (partial match).
  final String? tag;

  /// Country name (partial match); prefer [countryCode] when known.
  final String? country;

  /// ISO 3166-1 alpha-2, e.g. `JP`.
  final String? countryCode;

  /// Exact language name as listed by `/json/languages`.
  final String? language;
  final String? codec;

  /// Minimum bitrate in kbps.
  final int? bitrateMin;
  final int limit;
  final int offset;

  /// clickcount | votes | clicktrend | name | bitrate | changetimestamp |
  /// random
  final String order;
  final bool reverse;

  /// The app allows no cleartext traffic, so plain-http streams can't play.
  final bool httpsOnly;

  Map<String, String> toQueryParameters() => {
    if (name != null && name!.isNotEmpty) 'name': name!,
    if (tag != null && tag!.isNotEmpty) 'tag': tag!,
    if (countryCode != null && countryCode!.isNotEmpty)
      'countrycode': countryCode!
    else if (country != null && country!.isNotEmpty)
      'country': country!,
    if (language != null && language!.isNotEmpty) ...{
      'language': language!,
      'languageExact': 'true',
    },
    if (codec != null && codec!.isNotEmpty) 'codec': codec!,
    if (bitrateMin != null && bitrateMin! > 0) 'bitrateMin': '$bitrateMin',
    'limit': '$limit',
    'offset': '$offset',
    'order': order,
    'reverse': reverse.toString(),
    'hidebroken': 'true',
    if (httpsOnly) 'is_https': 'true',
  };
}

/// One entry of `/json/countries`, `/json/languages` or `/json/tags`.
class RadioBrowserFacet {
  const RadioBrowserFacet({
    required this.name,
    required this.stationCount,
    this.code,
  });

  final String name;
  final int stationCount;

  /// ISO country code (countries only).
  final String? code;
}

class RadioBrowserClient {
  RadioBrowserClient({
    http.Client? httpClient,
    this._prefs,
    this._priority,
  }) : _http = httpClient ?? createDiscoveryClient();

  final http.Client _http;
  final PrefsService? _prefs;
  final NetworkPriority? _priority;

  /// A request gives up after this many mirrors.
  static const maxMirrorsPerRequest = 3;

  /// Facets (countries, languages, tags) barely change: kept per session.
  final Map<String, List<RadioBrowserFacet>> _facetCache = {};

  /// One mirror resolution at a time; concurrent callers share it.
  Future<String>? _resolving;

  /// Candidate mirror bases, in resolution order.
  static const List<String> dnsNames = [
    'de1.api.radio-browser.info',
    'nl1.api.radio-browser.info',
    'at1.api.radio-browser.info',
    'fi1.api.radio-browser.info',
  ];

  /// Official servers-list endpoint used for mirror discovery.
  static const String serversListUrl =
      'https://all.api.radio-browser.info/json/servers';

  String? _cachedBase;

  /// The base URL currently in use (after [resolveMirror]).
  String? get activeBase => _cachedBase;

  /// Resolves a working mirror: the cached base if it answers, else the
  /// first of (servers list + DNS names) to answer a probe in parallel.
  /// Persists the winner in prefs. Concurrent callers share one resolution.
  Future<String> resolveMirror({Set<String> exclude = const {}}) {
    if (exclude.isNotEmpty) return _resolve(exclude);
    return _resolving ??= _resolve(const {}).whenComplete(
      () => _resolving = null,
    );
  }

  Future<String> _resolve(Set<String> exclude) async {
    // 1. Cached base from a previous run: usually alive, one cheap probe.
    final cached = _prefs?.getString(PrefsService.kRadioBrowserBase);
    if (cached != null &&
        cached.isNotEmpty &&
        !exclude.contains(cached) &&
        await _ping(cached)) {
      return _remember(cached);
    }

    // 2. Servers list (dynamic, covers dead DNS names) + static DNS names.
    final candidates = <String>{
      ...await _serverList(),
      ...dnsNames.map((n) => 'https://$n'),
    }..removeAll({...exclude, ?cached});

    final winner = await _firstAlive(candidates.toList());
    if (winner == null) {
      throw const RadioBrowserException('No reachable Radio Browser mirror');
    }
    return _remember(winner);
  }

  Future<String> _remember(String base) async {
    _cachedBase = base;
    await _prefs?.setString(PrefsService.kRadioBrowserBase, base);
    return base;
  }

  Future<List<String>> _serverList() async {
    try {
      final res = await _http
          .get(Uri.parse(serversListUrl))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return const [];
      final list = await decodeJsonOffThread(res.bodyBytes);
      if (list is! List) return const [];
      return [
        for (final s in list)
          if (s is Map && '${s['name'] ?? ''}'.isNotEmpty) 'https://${s['name']}',
      ];
    } catch (_) {
      return const []; // fall through to DNS names
    }
  }

  /// Probes all [bases] at once; the first to answer wins (null if none).
  Future<String?> _firstAlive(List<String> bases) {
    if (bases.isEmpty) return Future.value(null);
    final winner = Completer<String?>();
    var left = bases.length;
    for (final base in bases) {
      _ping(base).then((ok) {
        left--;
        if (winner.isCompleted) return;
        if (ok) {
          winner.complete(base);
        } else if (left == 0) {
          winner.complete(null);
        }
      });
    }
    return winner.future;
  }

  Future<bool> _ping(String base) async {
    try {
      final res = await _http
          .get(Uri.parse('$base/json/stats'))
          .timeout(AppConstants.mirrorProbeTimeout);
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Searches stations. Resolves a mirror lazily and retries the next
  /// mirror on failure.
  Future<List<RadioBrowserStation>> search(RadioBrowserQuery query) async {
    final list = await _getList(
      '/json/stations/search',
      query.toQueryParameters(),
    );
    return [
      for (final s in list)
        if (s is Map<String, dynamic>) RadioBrowserStation.fromJson(s),
    ];
  }

  /// Countries / languages / tags with station counts, biggest first.
  /// [kind] is `countries`, `languages` or `tags`.
  Future<List<RadioBrowserFacet>> facets(String kind, {int limit = 300}) async {
    final cached = _facetCache['$kind/$limit'];
    if (cached != null) return cached;
    final list = await _getList('/json/$kind', {
      'order': 'stationcount',
      'reverse': 'true',
      'hidebroken': 'true',
      'limit': '$limit',
    });
    return _facetCache['$kind/$limit'] = [
      for (final e in list)
        if (e is Map && '${e['name'] ?? ''}'.trim().isNotEmpty)
          RadioBrowserFacet(
            name: '${e['name']}'.trim(),
            stationCount: int.tryParse('${e['stationcount']}') ?? 0,
            code: e['iso_3166_1'] is String ? e['iso_3166_1'] as String : null,
          ),
    ];
  }

  /// GET [path] returning a JSON array, with mirror fallback (at most
  /// [maxMirrorsPerRequest] mirrors, each with the 10 s request timeout).
  Future<List<dynamic>> _getList(
    String path,
    Map<String, String> params,
  ) {
    Future<List<dynamic>> request() async {
      Object? lastError;
      final tried = <String>{};
      while (tried.length < maxMirrorsPerRequest) {
        String base;
        final cachedBase = _cachedBase;
        if (cachedBase != null && !tried.contains(cachedBase)) {
          base = cachedBase;
        } else {
          try {
            // Re-resolve, skipping mirrors already tried in this call.
            base = await resolveMirror(exclude: tried);
          } catch (e) {
            lastError = e;
            break; // nothing else answers: don't keep probing
          }
        }
        if (!tried.add(base)) break; // resolver returned a known mirror
        try {
          final uri = Uri.parse('$base$path').replace(queryParameters: params);
          final res = await _http
              .get(uri, headers: const {'User-Agent': 'ProjectAudio/1.0'})
              .timeout(AppConstants.requestTimeout);
          if (res.statusCode != 200) {
            lastError = RadioBrowserException(
              'HTTP ${res.statusCode} from $base',
            );
            if (_cachedBase == base) _cachedBase = null;
            continue;
          }
          final body = await decodeJsonOffThread(res.bodyBytes);
          if (body is List) return body;
          lastError = RadioBrowserException('Unexpected response from $base');
        } on TimeoutException {
          lastError = const RadioBrowserException(
            'Radio Browser is not answering — try again',
          );
          if (_cachedBase == base) _cachedBase = null;
        } catch (e) {
          lastError = e;
          if (_cachedBase == base) _cachedBase = null;
        }
      }
      throw lastError is RadioBrowserException
          ? lastError
          : RadioBrowserException('Radio Browser request failed: $lastError');
    }

    final priority = _priority;
    return priority == null ? request() : priority.run(request);
  }

  /// Top-voted stations (used for the "Popular" browse view).
  Future<List<RadioBrowserStation>> topVoted({int limit = 50}) =>
      search(RadioBrowserQuery(limit: limit, order: 'votes', reverse: true));

  /// Most-clicked stations.
  Future<List<RadioBrowserStation>> topClicked({int limit = 50}) => search(
    RadioBrowserQuery(limit: limit, order: 'clickcount', reverse: true),
  );

  void close() => _http.close();
}

class RadioBrowserException implements Exception {
  const RadioBrowserException(this.message);
  final String message;

  @override
  String toString() => 'RadioBrowserException: $message';
}
