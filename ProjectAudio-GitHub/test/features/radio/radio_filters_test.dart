import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:projectaudio/data/remote/radio_browser_client.dart';
import 'package:projectaudio/features/radio/application/radio_providers.dart';

void main() {
  group('BrowseQuery → Radio Browser parameters', () {
    test('defaults: popular, https only, no filters', () {
      final p = const BrowseQuery().toApi().toQueryParameters();
      expect(p['order'], 'clickcount');
      expect(p['reverse'], 'true');
      expect(p['is_https'], 'true');
      expect(p.keys, isNot(contains('tag')));
      expect(const BrowseQuery().isEmpty, isTrue);
    });

    test('all filters map to API names', () {
      const q = BrowseQuery(
        text: 'jazz fm',
        tag: 'jazz',
        countryCode: 'JP',
        countryName: 'Japan',
        language: 'japanese',
        codec: 'AAC',
        bitrateMin: 128,
        sort: BrowseSort.name,
      );
      final p = q.toApi().toQueryParameters();
      expect(p['name'], 'jazz fm');
      expect(p['tag'], 'jazz');
      expect(p['countrycode'], 'JP');
      expect(p.containsKey('country'), isFalse);
      expect(p['language'], 'japanese');
      expect(p['languageExact'], 'true');
      expect(p['codec'], 'AAC');
      expect(p['bitrateMin'], '128');
      expect(p['order'], 'name');
      expect(p['reverse'], 'false'); // A → Z
      expect(q.filterCount, 6);
    });
  });

  group('resolveStreamUrl', () {
    test('direct https stream is kept', () async {
      expect(
        await resolveStreamUrl(' https://s.example.com/live.mp3 '),
        'https://s.example.com/live.mp3',
      );
    });

    test('http and junk are refused with a reason', () async {
      await expectLater(
        resolveStreamUrl('http://s.example.com/live'),
        throwsA(isA<StreamUrlException>()),
      );
      await expectLater(
        resolveStreamUrl('not a url'),
        throwsA(isA<StreamUrlException>()),
      );
    });

    test(
      '.pls and .m3u playlists are opened; first https stream wins',
      () async {
        final client = MockClient((req) async {
          if (req.url.path.endsWith('.pls')) {
            return http.Response(
              '[playlist]\nFile1=http://plain.example.com/a\n'
              'File2=https://secure.example.com/b\nNumberOfEntries=2\n',
              200,
            );
          }
          return http.Response(
            '#EXTM3U\n#EXTINF:-1,Station\nhttps://secure.example.com/c\n',
            200,
          );
        });
        expect(
          await resolveStreamUrl(
            'https://x.example.com/listen.pls',
            client: client,
          ),
          'https://secure.example.com/b',
        );
        expect(
          await resolveStreamUrl(
            'https://x.example.com/listen.m3u',
            client: client,
          ),
          'https://secure.example.com/c',
        );
      },
    );

    test('playlist with only http streams explains why', () async {
      final client = MockClient(
        (_) async => http.Response('File1=http://plain.example.com/a', 200),
      );
      await expectLater(
        resolveStreamUrl('https://x.example.com/a.pls', client: client),
        throwsA(
          isA<StreamUrlException>().having(
            (e) => e.message,
            'message',
            contains('http://'),
          ),
        ),
      );
    });
  });

  test('RadioBrowserQuery prefers country code over name', () {
    final p = const RadioBrowserQuery(
      country: 'Japan',
      countryCode: 'JP',
    ).toQueryParameters();
    expect(p['countrycode'], 'JP');
    expect(p.containsKey('country'), isFalse);
  });
}
