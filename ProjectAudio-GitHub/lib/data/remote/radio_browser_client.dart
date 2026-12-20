/// Radio Browser API client with dynamic mirror discovery.
///
/// Mirrors are resolved at runtime (never a single hardcoded host): the
/// official DNS names and the servers JSON list are tried in order, the last
/// working base URL is cached in prefs, and every request falls back to the
/// next mirror on failure.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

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
  RadioBrowserClient({http.Client? httpClient, this._prefs})
    : _http = httpClient ?? http.Client();

  final http.Client _http;
  final PrefsService? _prefs;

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

  /// Resolves a working mirror. Order: cached base (if still alive) →
  /// servers JSON list → DNS names. Persists the winner in prefs.
  Future<String> resolveMirror({Set<String> exclude = const {}}) async {
    final candidates = <String>[];

    // 1. Cached base from a previous run.
    final cached = _prefs?.getString(PrefsService.kRadioBrowserBase);
    if (cached != null && cached.isNotEmpty) candidates.add(cached);

    // 2. Servers list (dynamic, covers dead DNS names).
    try {
      final res = await _http
          .get(Uri.parse(serversListUrl))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final list = jsonDecode(res.body) as List<dynamic>;
        for (final s in list) {
          final name = '${(s as Map<String, dynamic>)['name'] ?? ''}';
          if (name.isNotEmpty) candidates.add('https://$name');
        }
      }
    } catch (_) {
      /* fall through to DNS names */
    }

    // 3. Static DNS names as last resort.
    candidates.addAll(dnsNames.map((n) => 'https://$n'));

    final seen = <String>{...exclude};
    for (final base in candidates) {
      if (!seen.add(base)) continue;
      if (await _ping(base)) {
        _cachedBase = base;
        await _prefs?.setString(PrefsService.kRadioBrowserBase, base);
        return base;
      }
    }
    throw RadioBrowserException('No reachable Radio Browser mirror');
  }

  Future<bool> _ping(String base) async {
    try {
      final res = await _http
          .get(Uri.parse('$base/json/stats'))
          .timeout(const Duration(seconds: 6));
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
    final list = await _getList('/json/$kind', {
      'order': 'stationcount',
      'reverse': 'true',
      'hidebroken': 'true',
      'limit': '$limit',
    });
    return [
      for (final e in list)
        if (e is Map && '${e['name'] ?? ''}'.trim().isNotEmpty)
          RadioBrowserFacet(
            name: '${e['name']}'.trim(),
            stationCount: int.tryParse('${e['stationcount']}') ?? 0,
            code: e['iso_3166_1'] is String ? e['iso_3166_1'] as String : null,
          ),
    ];
  }

  /// GET [path] returning a JSON array, with mirror fallback.
  Future<List<dynamic>> _getList(
    String path,
    Map<String, String> params,
  ) async {
    Object? lastError;
    final tried = <String>{};
    for (var attempt = 0; attempt < dnsNames.length + 2; attempt++) {
      String base;
      if (_cachedBase != null && !tried.contains(_cachedBase)) {
        base = _cachedBase!;
      } else {
        try {
          // Re-resolve, skipping mirrors already tried in this call.
          base = await resolveMirror(exclude: tried);
        } catch (e) {
          lastError = e;
          continue;
        }
      }
      if (!tried.add(base)) continue; // resolver returned a known mirror
      try {
        final uri = Uri.parse('$base$path').replace(queryParameters: params);
        final res = await _http
            .get(uri, headers: const {'User-Agent': 'ProjectAudio/1.0'})
            .timeout(const Duration(seconds: 10));
        if (res.statusCode != 200) {
          lastError = RadioBrowserException(
            'HTTP ${res.statusCode} from $base',
          );
          continue;
        }
        final body = jsonDecode(
          utf8.decode(res.bodyBytes, allowMalformed: true),
        );
        if (body is List) return body;
        lastError = RadioBrowserException('Unexpected response from $base');
      } catch (e) {
        lastError = e;
      }
    }
    throw RadioBrowserException('Radio Browser request failed: $lastError');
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
