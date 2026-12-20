import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:projectaudio/core/services/prefs_service.dart';
import 'package:projectaudio/data/remote/radio_browser_client.dart';

/// Routes a request to a canned response by URL substring.
typedef Route = http.Response Function(http.Request req);

MockClient mockClient(Route route) => MockClient((req) async => route(req));

http.Response jsonRes(Object body, {int status = 200}) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

void main() {
  group('RadioBrowserStation.fromJson', () {
    test('parses API fields and tolerates nulls/strings', () {
      final s = RadioBrowserStation.fromJson({
        'stationuuid': 'abc-123',
        'name': 'FIP',
        'url_resolved': 'https://stream.example/fip.mp3',
        'codec': 'MP3',
        'bitrate': 128,
        'votes': 500,
        'clickcount': '42',
        'homepage': null,
        'favicon': '',
      });
      expect(s.stationUuid, 'abc-123');
      expect(s.name, 'FIP');
      expect(s.bestUrl, 'https://stream.example/fip.mp3');
      expect(s.codec, 'MP3');
      expect(s.bitrate, 128);
      expect(s.votes, 500);
      expect(s.clickCount, 42);
      expect(s.homepage, isNull);
      expect(s.favicon, isNull); // empty string → null
    });

    test('bestUrl is null when url_resolved missing', () {
      final s = RadioBrowserStation.fromJson({
        'stationuuid': 'x',
        'name': 'Broken',
      });
      expect(s.bestUrl, isNull);
    });
  });

  group('RadioBrowserQuery', () {
    test('builds query parameters with hidebroken', () {
      final q = RadioBrowserQuery(
        name: 'jazz',
        tag: 'sax',
        country: 'France',
        limit: 10,
      );
      final p = q.toQueryParameters();
      expect(p['name'], 'jazz');
      expect(p['tag'], 'sax');
      expect(p['country'], 'France');
      expect(p['limit'], '10');
      expect(p['hidebroken'], 'true');
      expect(p['order'], 'clickcount');
    });

    test('omits empty filters', () {
      final p = const RadioBrowserQuery().toQueryParameters();
      expect(p.containsKey('name'), isFalse);
      expect(p.containsKey('tag'), isFalse);
    });
  });

  group('RadioBrowserClient', () {
    test('resolveMirror prefers cached base when alive', () async {
      final client = RadioBrowserClient(
        httpClient: mockClient((req) {
          if (req.url.path.endsWith('/json/stats')) return jsonRes({});
          return jsonRes([]); // servers list
        }),
        prefs: _FakePrefs({
          'radio_browser_base': 'https://de1.api.radio-browser.info',
        }),
      );
      final base = await client.resolveMirror();
      expect(base, 'https://de1.api.radio-browser.info');
      expect(client.activeBase, base);
    });

    test(
      'resolveMirror falls back to servers list when cache is dead',
      () async {
        final client = RadioBrowserClient(
          httpClient: mockClient((req) {
            if (req.url.path.endsWith('/json/stats')) {
              // Only the servers-list mirror responds.
              return req.url.host == 'nl1.api.radio-browser.info'
                  ? jsonRes({})
                  : http.Response('not found', 404);
            }
            return jsonRes([
              {'name': 'de1.api.radio-browser.info'},
              {'name': 'nl1.api.radio-browser.info'},
            ]);
          }),
          prefs: _FakePrefs({'radio_browser_base': 'https://dead.example'}),
        );
        final base = await client.resolveMirror();
        expect(base, 'https://nl1.api.radio-browser.info');
      },
    );

    test(
      'resolveMirror falls back to DNS names when servers list fails',
      () async {
        final client = RadioBrowserClient(
          httpClient: mockClient((req) {
            if (req.url.path.endsWith('/json/stats')) {
              return req.url.host == 'fi1.api.radio-browser.info'
                  ? jsonRes({})
                  : http.Response('nope', 500);
            }
            return http.Response('boom', 500); // servers list down
          }),
        );
        final base = await client.resolveMirror();
        expect(base, 'https://fi1.api.radio-browser.info');
      },
    );

    test('resolveMirror throws when nothing is reachable', () async {
      final client = RadioBrowserClient(
        httpClient: mockClient((req) => http.Response('down', 503)),
      );
      expect(
        () => client.resolveMirror(),
        throwsA(isA<RadioBrowserException>()),
      );
    });

    test('search hits /json/stations/search and parses results', () async {
      http.Request? captured;
      final client = RadioBrowserClient(
        httpClient: mockClient((req) {
          captured = req;
          if (req.url.path.endsWith('/json/stats')) return jsonRes({});
          return jsonRes([
            {
              'stationuuid': 'u1',
              'name': 'Jazz FM',
              'url_resolved': 'https://j.fm/s',
              'bitrate': 192,
            },
          ]);
        }),
      );
      final results = await client.search(
        const RadioBrowserQuery(name: 'jazz'),
      );
      expect(results.single.name, 'Jazz FM');
      expect(results.single.bestUrl, 'https://j.fm/s');
      expect(captured!.url.path, '/json/stations/search');
      expect(captured!.url.queryParameters['name'], 'jazz');
      expect(captured!.url.queryParameters['hidebroken'], 'true');
    });

    test('search retries the next mirror on non-200', () async {
      final client = RadioBrowserClient(
        httpClient: mockClient((req) {
          if (req.url.path.endsWith('/json/stats')) return jsonRes({});
          if (req.url.path.endsWith('/json/stations/search')) {
            // First mirror 500s, second succeeds.
            return req.url.host == 'de1.api.radio-browser.info'
                ? http.Response('err', 500)
                : jsonRes([
                    {'stationuuid': 'u2', 'name': 'Retry FM'},
                  ]);
          }
          return jsonRes([]); // servers list
        }),
      );
      final results = await client.search(const RadioBrowserQuery(name: 'x'));
      expect(results.single.name, 'Retry FM');
    });

    test('topVoted orders by votes', () async {
      http.Request? captured;
      final client = RadioBrowserClient(
        httpClient: mockClient((req) {
          captured = req;
          if (req.url.path.endsWith('/json/stats')) return jsonRes({});
          return jsonRes([]);
        }),
      );
      await client.topVoted(limit: 5);
      expect(captured!.url.queryParameters['order'], 'votes');
      expect(captured!.url.queryParameters['reverse'], 'true');
      expect(captured!.url.queryParameters['limit'], '5');
    });
  });
}

/// Minimal PrefsService stand-in (avoids SharedPreferences mock setup).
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
