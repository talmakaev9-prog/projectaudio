/// Typed client for the Radiko proxy at `radiko-proxy.example.com/v1/radiko`.
///
/// The app never talks to Radiko directly: the proxy handles authentication,
/// area checks, token refresh and HLS playlist rewriting. Every request except
/// `/health` carries the shared key — as `?k=<key>` for anything handed to the
/// audio player (segment requests cannot carry headers) and as either form for
/// JSON calls.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/constants.dart';
import '../../core/services/prefs_service.dart';

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

/// `{ok, version, features:{proxyKeyRequired, radiko, radikoSchedule}}`.
class RadikoHealth {
  const RadikoHealth({
    required this.ok,
    this.version,
    this.proxyKeyRequired = false,
    this.radiko = false,
    this.radikoSchedule = false,
  });

  final bool ok;
  final String? version;
  final bool proxyKeyRequired;
  final bool radiko;
  final bool radikoSchedule;

  factory RadikoHealth.fromJson(Map<String, dynamic> json) {
    final features = json['features'];
    return RadikoHealth(
      ok: json['ok'] == true,
      version: json['version'] is Object ? '${json['version']}' : null,
      proxyKeyRequired: features is Map && features['proxyKeyRequired'] == true,
      radiko: features is Map && features['radiko'] == true,
      radikoSchedule: features is Map && features['radikoSchedule'] == true,
    );
  }
}

/// `{areaId, areaName, premium, expiresAt}` — `expiresAt` is epoch ms.
class RadikoAreaInfo {
  const RadikoAreaInfo({
    required this.areaId,
    this.areaName,
    this.premium = false,
    this.expiresAt,
  });

  final String areaId;
  final String? areaName;
  final bool premium;

  /// Epoch ms; null when the server reports no expiry.
  final int? expiresAt;

  factory RadikoAreaInfo.fromJson(Map<String, dynamic> json) => RadikoAreaInfo(
    areaId: '${json['areaId'] ?? ''}',
    areaName: json['areaName'] is Object ? '${json['areaName']}' : null,
    premium: json['premium'] == true,
    expiresAt: json['expiresAt'] is int
        ? json['expiresAt'] as int
        : int.tryParse('${json['expiresAt']}'),
  );
}

/// One Radiko station from `/stations`.
class RadikoStation {
  const RadikoStation({
    required this.id,
    required this.name,
    this.asciiName,
    this.logo,
    this.banner,
    this.href,
    this.areaId,
    this.timefree = false,
  });

  final String id;
  final String name;
  final String? asciiName;
  final String? logo;
  final String? banner;
  final String? href;

  /// Area the station belongs to (JP13 = Tokyo, ...).
  final String? areaId;

  /// Whether past programmes can be replayed via `/timefree`.
  final bool timefree;

  factory RadikoStation.fromJson(Map<String, dynamic> json) => RadikoStation(
    id: '${json['id'] ?? ''}',
    name: '${json['name'] ?? ''}',
    asciiName: json['asciiName'] is Object ? '${json['asciiName']}' : null,
    logo: json['logo'] is Object ? '${json['logo']}' : null,
    banner: json['banner'] is Object ? '${json['banner']}' : null,
    href: json['href'] is Object ? '${json['href']}' : null,
    areaId: json['areaId'] is Object ? '${json['areaId']}' : null,
    timefree: json['timefree'] == true,
  );
}

/// `{areaId, stations:[...]}` from `/stations`.
class RadikoStationList {
  const RadikoStationList({required this.areaId, required this.stations});

  final String areaId;
  final List<RadikoStation> stations;

  factory RadikoStationList.fromJson(Map<String, dynamic> json) =>
      RadikoStationList(
        areaId: '${json['areaId'] ?? ''}',
        stations: [
          for (final s in (json['stations'] as List? ?? const []))
            RadikoStation.fromJson(s as Map<String, dynamic>),
        ],
      );
}

/// One programme entry (`/now` values and `/schedule` items).
class RadikoProgramme {
  const RadikoProgramme({
    required this.title,
    this.performer,
    this.description,
    this.image,
    this.startsAt,
    this.endsAt,

    /// Radiko timestamp `YYYYMMDDHHmmss` (JST) — schedule only.
    this.ft,

    /// Radiko timestamp `YYYYMMDDHHmmss` (JST) — schedule only.
    this.to,
  });

  final String title;
  final String? performer;
  final String? description;
  final String? image;

  /// Epoch ms.
  final int? startsAt;
  final int? endsAt;
  final String? ft;
  final String? to;

  factory RadikoProgramme.fromJson(Map<String, dynamic> json) =>
      RadikoProgramme(
        title: '${json['title'] ?? ''}',
        performer: json['performer'] is Object ? '${json['performer']}' : null,
        description: json['description'] is Object
            ? '${json['description']}'
            : null,
        image: json['image'] is Object ? '${json['image']}' : null,
        startsAt: _epochMs(json['startsAt']),
        endsAt: _epochMs(json['endsAt']),
        ft: json['ft'] is Object ? '${json['ft']}' : null,
        to: json['to'] is Object ? '${json['to']}' : null,
      );

  static int? _epochMs(Object? v) =>
      v == null ? null : (v is int ? v : int.tryParse('$v'));
}

/// Typed error codes returned by the proxy.
enum RadikoErrorCode {
  invalidProxyKey, // 401
  outsideArea, // 403 — station outside server area; needs Premium
  outOfArea, // 451 — server not on a Japanese IP (VPN down)
  upstream, // 502 — Radiko failed temporarily
  invalidStation, // 400
  invalidParams, // 400
  network, // timeout / socket / DNS
  unknown,
}

/// Typed exception for every Radiko proxy failure.
class RadikoApiException implements Exception {
  const RadikoApiException({
    required this.code,
    required this.message,
    this.statusCode,
    this.endpoint,
  });

  final RadikoErrorCode code;
  final String message;
  final int? statusCode;
  final String? endpoint;

  /// User-facing hint shown next to a retry action.
  String get displayMessage => switch (code) {
    RadikoErrorCode.invalidProxyKey => 'Check your proxy key in Settings',
    RadikoErrorCode.outsideArea => 'Station is outside the server’s area — needs Radiko Premium on the server',
    RadikoErrorCode.outOfArea => 'Server unavailable in this region',
    RadikoErrorCode.upstream => 'Radiko failed temporarily — try again',
    RadikoErrorCode.invalidStation || RadikoErrorCode.invalidParams =>
      message, // request-building error, already descriptive
    RadikoErrorCode.network => 'Network error — check your connection',
    RadikoErrorCode.unknown => message,
  };

  /// Whether the UI should offer a retry action.
  bool get retryable => switch (code) {
    RadikoErrorCode.outOfArea ||
    RadikoErrorCode.upstream ||
    RadikoErrorCode.network ||
    RadikoErrorCode.unknown => true,
    _ => false,
  };

  @override
  String toString() =>
      'RadikoApiException(${code.name}${statusCode != null ? ', $statusCode' : ''}): $message';
}
// ---------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------

class RadikoApi {
  RadikoApi({http.Client? httpClient, this.prefs, this.keyProvider})
    : _http = httpClient ?? http.Client();

  final http.Client _http;
  final PrefsService? prefs;

  /// Source of the proxy key (normally [SecureSettings.radikoProxyKey]).
  /// When null, the legacy prefs entry is used.
  final String Function()? keyProvider;

  /// JSON call timeout (spec: 10 s).
  static const jsonTimeout = Duration(seconds: 10);

  // ---- Configuration -------------------------------------------------------

  /// Base URL, e.g. `https://radiko-proxy.example.com/v1/radiko`.
  /// Editable in Settings; falls back to [AppConstants.radikoProxyBase].
  String get baseUrl {
    final v = prefs?.getString(PrefsService.kRadikoBaseUrl);
    return (v != null && v.isNotEmpty)
        ? _trimTrailingSlash(v)
        : AppConstants.radikoProxyBase;
  }

  /// Shared proxy key (Settings). Empty string when unset.
  String get proxyKey {
    final fromProvider = keyProvider?.call();
    if (fromProvider != null) return fromProvider;
    return prefs?.getString(PrefsService.kRadikoProxyKey) ?? '';
  }

  /// Logo / programme image URL for an image widget. Proxy-hosted (or
  /// relative) images get `?k=`; third-party CDN images are used as-is so
  /// the key never leaks to other hosts.
  Uri? artworkUrl(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final base = Uri.parse(baseUrl);
    final parsed = Uri.tryParse(raw);
    if (parsed == null) return null;
    if (!parsed.hasScheme) {
      return imageUrl(base.resolveUri(parsed).toString());
    }
    return parsed.host == base.host ? imageUrl(raw) : parsed;
  }

  static String _trimTrailingSlash(String s) =>
      s.endsWith('/') ? s.substring(0, s.length - 1) : s;

  // ---- URL builders (pure, unit-tested) ------------------------------------

  /// JSON endpoint URL. Key goes in the query for simplicity.
  Uri apiUrl(String path, {Map<String, String>? query}) =>
      _buildUri('$baseUrl$path', query: query, withKey: true);

  /// Live HLS playlist URL handed to the audio player — key MUST be in the
  /// query because segment requests cannot carry custom headers.
  Uri livePlaylistUrl(String stationId) =>
      _buildUri('$baseUrl/live/$stationId/playlist.m3u8', withKey: true);

  /// Timefree (past programme) HLS playlist URL. [ft]/[to] are copied verbatim
  /// from `/schedule` (`YYYYMMDDHHmmss`, JST).
  Uri timefreePlaylistUrl(
    String stationId, {
    required String ft,
    required String to,
  }) => _buildUri(
    '$baseUrl/timefree/$stationId/playlist.m3u8',
    query: {'ft': ft, 'to': to},
    withKey: true,
  );

  /// Image URL (station logo / programme art) — key in query so the player or
  /// an `Image.network` widget can fetch it without headers.
  Uri imageUrl(String url) => _buildUri(url, withKey: true);

  Uri _buildUri(
    String raw, {
    Map<String, String>? query,
    bool withKey = false,
  }) {
    var uri = Uri.parse(raw);
    final params = <String, String>{...?query};
    if (withKey && proxyKey.isNotEmpty) params['k'] = proxyKey;
    if (params.isNotEmpty) {
      uri = uri.replace(queryParameters: {...uri.queryParameters, ...params});
    }
    return uri;
  }

  // ---- Endpoints -----------------------------------------------------------

  /// `GET /health` — no key needed.
  Future<RadikoHealth> health() async {
    final res = await _get(Uri.parse('$baseUrl/health'), endpoint: '/health');
    return RadikoHealth.fromJson(_decodeMap(res, '/health'));
  }

  /// `GET /area` — server-detected area.
  Future<RadikoAreaInfo> area() async {
    final res = await _get(apiUrl('/area'), endpoint: '/area');
    return RadikoAreaInfo.fromJson(_decodeMap(res, '/area'));
  }

  /// `GET /stations?area=JP13` — [area] optional (server default when null).
  Future<RadikoStationList> stations({String? area}) async {
    final res = await _get(
      apiUrl('/stations', query: area == null ? null : {'area': area}),
      endpoint: '/stations',
    );
    return RadikoStationList.fromJson(_decodeMap(res, '/stations'));
  }

  /// `GET /now?area=JP13` — map of stationId → current programme.
  Future<Map<String, RadikoProgramme>> now({String? area}) async {
    final res = await _get(
      apiUrl('/now', query: area == null ? null : {'area': area}),
      endpoint: '/now',
    );
    final map = _decodeMap(res, '/now');
    return {
      for (final e in map.entries)
        e.key: RadikoProgramme.fromJson(e.value as Map<String, dynamic>),
    };
  }

  /// `GET /schedule/{stationId}` — past week of programmes.
  Future<List<RadikoProgramme>> schedule(String stationId) async {
    final res = await _get(
      apiUrl('/schedule/$stationId'),
      endpoint: '/schedule',
    );
    final body = _decode(res, '/schedule');
    if (body is List) {
      return [
        for (final e in body)
          RadikoProgramme.fromJson(e as Map<String, dynamic>),
      ];
    }
    // Tolerate `{items:[...]}` / `{schedule:[...]}` wrappers.
    if (body is Map<String, dynamic>) {
      final list = body['items'] ?? body['schedule'];
      if (list is List) {
        return [
          for (final e in list)
            RadikoProgramme.fromJson(e as Map<String, dynamic>),
        ];
      }
    }
    throw const RadikoApiException(
      code: RadikoErrorCode.unknown,
      message: 'Unexpected /schedule response shape',
      endpoint: '/schedule',
    );
  }

  /// Settings "Test connection": `/health` then `/area`. Returns both.
  Future<({RadikoHealth health, RadikoAreaInfo area})> testConnection() async {
    final h = await health();
    final a = await area();
    return (health: h, area: a);
  }

  // ---- HTTP plumbing -------------------------------------------------------

  Future<http.Response> _get(Uri uri, {required String endpoint}) async {
    http.Response res;
    try {
      // The key also travels as `?k=` (added by [apiUrl]); the header is
      // sent too so proxies that strip query strings still authenticate.
      final key = proxyKey;
      res = await _http
          .get(
            uri,
            headers: {
              if (key.isNotEmpty && endpoint != '/health') 'X-Proxy-Key': key,
            },
          )
          .timeout(jsonTimeout);
    } on TimeoutException {
      throw RadikoApiException(
        code: RadikoErrorCode.network,
        message: 'Request to $endpoint timed out after 10 s',
        endpoint: endpoint,
      );
    } catch (e) {
      throw RadikoApiException(
        code: RadikoErrorCode.network,
        message: 'Request to $endpoint failed: $e',
        endpoint: endpoint,
      );
    }

    if (res.statusCode == 200) return res;

    // Error mapping: typed JSON `{error, message?}` first, then HTTP status.
    String? jsonError;
    String? jsonMessage;
    try {
      final body = jsonDecode(res.body);
      if (body is Map<String, dynamic>) {
        jsonError = body['error'] is Object ? '${body['error']}' : null;
        jsonMessage = body['message'] is Object ? '${body['message']}' : null;
      }
    } catch (_) {
      /* non-JSON error body */
    }

    throw _mapError(res.statusCode, endpoint, jsonError, jsonMessage);
  }

  RadikoApiException _mapError(
    int status,
    String endpoint,
    String? jsonError,
    String? jsonMessage,
  ) {
    final code = switch (status) {
      401 => RadikoErrorCode.invalidProxyKey,
      403 => RadikoErrorCode.outsideArea,
      451 => RadikoErrorCode.outOfArea,
      502 => RadikoErrorCode.upstream,
      400 => switch (jsonError) {
        'invalid_station' => RadikoErrorCode.invalidStation,
        'invalid_params' => RadikoErrorCode.invalidParams,
        _ => RadikoErrorCode.invalidParams,
      },
      _ => RadikoErrorCode.unknown,
    };
    final message = jsonMessage ?? jsonError ?? 'HTTP $status from $endpoint';
    return RadikoApiException(
      code: code,
      message: message,
      statusCode: status,
      endpoint: endpoint,
    );
  }

  dynamic _decode(http.Response res, String endpoint) {
    try {
      // Station and programme names are Japanese: decode the bytes as UTF-8
      // instead of trusting the response charset (latin1 when missing).
      return jsonDecode(utf8.decode(res.bodyBytes, allowMalformed: true));
    } catch (_) {
      throw RadikoApiException(
        code: RadikoErrorCode.unknown,
        message: 'Invalid JSON from $endpoint',
        statusCode: res.statusCode,
        endpoint: endpoint,
      );
    }
  }

  Map<String, dynamic> _decodeMap(http.Response res, String endpoint) {
    final body = _decode(res, endpoint);
    if (body is Map<String, dynamic>) return body;
    throw RadikoApiException(
      code: RadikoErrorCode.unknown,
      message: 'Expected JSON object from $endpoint',
      statusCode: res.statusCode,
      endpoint: endpoint,
    );
  }

  void close() => _http.close();
}
