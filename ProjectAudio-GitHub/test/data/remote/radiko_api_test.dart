import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:projectaudio/core/services/prefs_service.dart';
import 'package:projectaudio/data/remote/radiko_api.dart';

typedef Route = Object Function(http.Request req);

MockClient mockClient(Route route) => MockClient((req) async {
  final r = route(req);
  if (r is http.Response) return r;
  return http.Response(
    jsonEncode(r),
    200,
    headers: {'content-type': 'application/json'},
  );
});

http.Response rawRes(Object body, {int status = 200}) => http.Response(
  body is String ? body : jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

/// Minimal PrefsService stand-in.
class _FakePrefs implements PrefsService {
  _FakePrefs([Map<String, String>? initial]) : _map = {...?initial};
  final Map<String, String> _map;

  @override
  String? getString(String key) => _map[key];
  @override
  Future<void> setString(String key, String value) async => _map[key] = value;
  @override
  int getInt(String key, {int fallback = 0}) => fallback;
  @override
  Future<void> setInt(String key, int value) async {}
  @override
  double getDouble(String key, {double fallback = 1.0}) => fallback;
  @override
  Future<void> setDouble(String key, double value) async {}
  @override
  bool getBool(String key, {bool fallback = false}) => fallback;
  @override
  Future<void> setBool(String key, bool value) async {}
  @override
  List<String> getStringList(String key) => const [];
  @override
  Future<void> setStringList(String key, List<String> value) async {}
  @override
  Future<void> remove(String key) async => _map.remove(key);
}

RadikoApi client(Route route, {PrefsService? prefs}) => RadikoApi(
  httpClient: mockClient(route),
  prefs: prefs ?? _FakePrefs({'radiko_proxy_key': 'SECRET'}),
);

void main() {
  group('Models', () {
    test('RadikoHealth parses features map', () {
      final h = RadikoHealth.fromJson({
        'ok': true,
        'version': '1.4.0',
        'features': {
          'proxyKeyRequired': true,
          'radiko': true,
          'radikoSchedule': false,
        },
      });
      expect(h.ok, isTrue);
      expect(h.version, '1.4.0');
      expect(h.proxyKeyRequired, isTrue);
      expect(h.radiko, isTrue);
      expect(h.radikoSchedule, isFalse);
    });

    test('RadikoAreaInfo parses epoch-ms expiry', () {
      final a = RadikoAreaInfo.fromJson({
        'areaId': 'JP13',
        'areaName': 'Tokyo',
        'premium': true,
        'expiresAt': 1735689600000,
      });
      expect(a.areaId, 'JP13');
      expect(a.premium, isTrue);
      expect(a.expiresAt, 1735689600000);
    });

    test('RadikoStation parses timefree + area', () {
      final s = RadikoStation.fromJson({
        'id': 'QNN',
        'name': 'TBS Radio',
        'asciiName': 'QNN',
        'logo': 'https://img.example/qnn.png',
        'areaId': 'JP13',
        'timefree': true,
      });
      expect(s.id, 'QNN');
      expect(s.timefree, isTrue);
      expect(s.areaId, 'JP13');
    });

    test('RadikoProgramme parses epoch ms and ft/to verbatim', () {
      final p = RadikoProgramme.fromJson({
        'title': 'News',
        'performer': null,
        'startsAt': 1735600000000,
        'endsAt': '1735603600000',
        'ft': '20250101090000',
        'to': '20250101100000',
      });
      expect(p.title, 'News');
      expect(p.startsAt, 1735600000000);
      expect(p.endsAt, 1735603600000); // string → int
      expect(p.ft, '20250101090000');
      expect(p.to, '20250101100000');
    });

    test('RadikoStationList parses stations array', () {
      final l = RadikoStationList.fromJson({
        'areaId': 'JP13',
        'stations': [
          {'id': 'QNN', 'name': 'TBS'},
          {'id': 'LFP', 'name': 'Nippon'},
        ],
      });
      expect(l.stations.length, 2);
      expect(l.stations[1].id, 'LFP');
    });
  });

  group('URL building', () {
    test('apiUrl appends ?k= key and query params', () {
      final c = client((_) => {});
      final uri = c.apiUrl('/stations', query: {'area': 'JP13'});
      expect(
        uri.toString(),
        'https://radiko-proxy.example.com/v1/radiko/stations?area=JP13&k=SECRET',
      );
    });

    test('livePlaylistUrl puts key in query (player segments)', () {
      final c = client((_) => {});
      expect(
        c.livePlaylistUrl('QNN').toString(),
        'https://radiko-proxy.example.com/v1/radiko/live/QNN/playlist.m3u8?k=SECRET',
      );
    });

    test('timefreePlaylistUrl keeps ft/to verbatim + key', () {
      final c = client((_) => {});
      final uri = c.timefreePlaylistUrl(
        'QNN',
        ft: '20250101090000',
        to: '20250101100000',
      );
      expect(
        uri.toString(),
        'https://radiko-proxy.example.com/v1/radiko/timefree/QNN/playlist.m3u8'
        '?ft=20250101090000&to=20250101100000&k=SECRET',
      );
    });

    test('custom base URL from prefs is used, trailing slash trimmed', () {
      final c = client(
        (_) => {},
        prefs: _FakePrefs({
          'radiko_proxy_key': 'K',
          'radiko_base_url': 'https://proxy.example.com/v1/radiko/',
        }),
      );
      expect(c.baseUrl, 'https://proxy.example.com/v1/radiko');
      expect(
        c.livePlaylistUrl('LFP').toString(),
        'https://proxy.example.com/v1/radiko/live/LFP/playlist.m3u8?k=K',
      );
    });

    test('no key configured → no k param', () {
      final c = client((_) => {}, prefs: _FakePrefs());
      expect(c.livePlaylistUrl('QNN').queryParameters, isEmpty);
    });
  });

  group('Endpoints', () {
    test('health sends no key and parses body', () async {
      http.Request? captured;
      final c = client((req) {
        captured = req;
        return {'ok': true, 'version': '1.0'};
      });
      final h = await c.health();
      expect(h.ok, isTrue);
      expect(captured!.url.queryParameters.containsKey('k'), isFalse);
    });

    test('stations sends key + optional area', () async {
      http.Request? captured;
      final c = client((req) {
        captured = req;
        return {
          'areaId': 'JP13',
          'stations': [
            {'id': 'QNN', 'name': 'TBS'},
          ],
        };
      });
      final list = await c.stations(area: 'JP13');
      expect(list.stations.single.name, 'TBS');
      expect(captured!.url.queryParameters['area'], 'JP13');
      expect(captured!.url.queryParameters['k'], 'SECRET');

      final list2 = await c.stations();
      expect(captured!.url.queryParameters.containsKey('area'), isFalse);
      expect(list2.areaId, 'JP13');
    });

    test('now returns map of stationId → programme', () async {
      final c = client(
        (_) => {
          'QNN': {'title': 'News', 'startsAt': 1},
          'LFP': {'title': 'Music'},
        },
      );
      final now = await c.now();
      expect(now.keys, containsAll(['QNN', 'LFP']));
      expect(now['QNN']!.title, 'News');
    });

    test('schedule parses list body with ft/to', () async {
      http.Request? captured;
      final c = client((req) {
        captured = req;
        return [
          {'title': 'A', 'ft': '20250101090000', 'to': '20250101100000'},
        ];
      });
      final items = await c.schedule('QNN');
      expect(items.single.ft, '20250101090000');
      expect(captured!.url.path, '/v1/radiko/schedule/QNN');
    });

    test('schedule tolerates {items:[...]} wrapper', () async {
      final c = client(
        (_) => {
          'items': [
            {'title': 'B'},
          ],
        },
      );
      expect((await c.schedule('QNN')).single.title, 'B');
    });

    test('testConnection calls health then area', () async {
      final paths = <String>[];
      final c = client((req) {
        paths.add(req.url.path);
        return req.url.path.endsWith('/health')
            ? {'ok': true}
            : {'areaId': 'JP13'};
      });
      final r = await c.testConnection();
      expect(r.health.ok, isTrue);
      expect(r.area.areaId, 'JP13');
      expect(paths, ['/v1/radiko/health', '/v1/radiko/area']);
    });
  });

  group('Error mapping', () {
    test('401 → invalidProxyKey with Settings hint', () async {
      final c = client(
        (_) => rawRes({'error': 'invalid_proxy_key'}, status: 401),
      );
      try {
        await c.stations();
        fail('should throw');
      } on RadikoApiException catch (e) {
        expect(e.code, RadikoErrorCode.invalidProxyKey);
        expect(e.statusCode, 401);
        expect(e.displayMessage, 'Check your proxy key in Settings');
        expect(e.retryable, isFalse);
      }
    });

    test('403 → outsideArea', () async {
      final c = client((_) => rawRes({'error': 'outside-area'}, status: 403));
      try {
        await c.now();
        fail('should throw');
      } on RadikoApiException catch (e) {
        expect(e.code, RadikoErrorCode.outsideArea);
        expect(e.displayMessage, contains('Premium'));
      }
    });

    test('451 → outOfArea, retryable', () async {
      final c = client((_) => rawRes({'error': 'out-of-area'}, status: 451));
      try {
        await c.schedule('QNN');
        fail('should throw');
      } on RadikoApiException catch (e) {
        expect(e.code, RadikoErrorCode.outOfArea);
        expect(e.displayMessage, 'Server unavailable in this region');
        expect(e.retryable, isTrue);
      }
    });

    test('502 → upstream, retryable', () async {
      final c = client((_) => rawRes({'error': 'upstream'}, status: 502));
      try {
        await c.health();
        fail('should throw');
      } on RadikoApiException catch (e) {
        expect(e.code, RadikoErrorCode.upstream);
        expect(e.retryable, isTrue);
      }
    });

    test('400 invalid_station vs invalid_params', () async {
      final c1 = client(
        (_) => rawRes({'error': 'invalid_station'}, status: 400),
      );
      final c2 = client(
        (_) => rawRes({'error': 'invalid_params'}, status: 400),
      );
      await expectLater(
        c1.schedule('ZZZ'),
        throwsA(
          isA<RadikoApiException>().having(
            (e) => e.code,
            'code',
            RadikoErrorCode.invalidStation,
          ),
        ),
      );
      await expectLater(
        c2.stations(area: 'XX'),
        throwsA(
          isA<RadikoApiException>().having(
            (e) => e.code,
            'code',
            RadikoErrorCode.invalidParams,
          ),
        ),
      );
    });

    test('400 without error field defaults to invalidParams', () async {
      final c = client((_) => rawRes('bad request', status: 400));
      await expectLater(
        c.stations(),
        throwsA(
          isA<RadikoApiException>().having(
            (e) => e.code,
            'code',
            RadikoErrorCode.invalidParams,
          ),
        ),
      );
    });

    test('network error → network code, retryable', () async {
      final c = RadikoApi(
        httpClient: MockClient((_) async => throw http.ClientException('boom')),
        prefs: _FakePrefs({'radiko_proxy_key': 'K'}),
      );
      await expectLater(
        c.stations(),
        throwsA(
          isA<RadikoApiException>()
              .having((e) => e.code, 'code', RadikoErrorCode.network)
              .having((e) => e.retryable, 'retryable', isTrue),
        ),
      );
    });

    test('timeout → network code with 10 s message', () async {
      final c = RadikoApi(
        httpClient: MockClient((_) async => throw TimeoutException('slow')),
        prefs: _FakePrefs({'radiko_proxy_key': 'K'}),
      );
      await expectLater(
        c.health(),
        throwsA(
          isA<RadikoApiException>()
              .having((e) => e.code, 'code', RadikoErrorCode.network)
              .having((e) => e.message, 'message', contains('timed out')),
        ),
      );
    });

    test('invalid JSON on 200 → unknown error', () async {
      final c = client((_) => rawRes('<html>oops</html>'));
      await expectLater(
        c.stations(),
        throwsA(
          isA<RadikoApiException>().having(
            (e) => e.code,
            'code',
            RadikoErrorCode.unknown,
          ),
        ),
      );
    });

    test('JSON message overrides generic status text', () async {
      final c = client(
        (_) => rawRes({
          'error': 'upstream',
          'message': 'Radiko said no',
        }, status: 502),
      );
      await expectLater(
        c.health(),
        throwsA(
          isA<RadikoApiException>().having(
            (e) => e.message,
            'message',
            'Radiko said no',
          ),
        ),
      );
    });
  });
}
