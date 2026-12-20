import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:projectaudio/core/services/prefs_service.dart';
import 'package:projectaudio/core/services/secure_settings.dart';
import 'package:projectaudio/core/services/storage_service.dart';
import 'package:projectaudio/data/audio/audio_playback_handler.dart';
import 'package:projectaudio/data/remote/radiko_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('SecureSettings', () {
    test(
      'migrates a legacy plaintext proxy key out of shared_preferences',
      () async {
        SharedPreferences.setMockInitialValues({
          PrefsService.kRadikoProxyKey: 'OLDKEY',
        });
        final prefs = await PrefsService.create();
        final store = MemorySecureStore();

        final s = await SecureSettings.load(store: store, prefs: prefs);

        expect(s.radikoProxyKey, 'OLDKEY');
        expect(await store.read(SecureSettings.kRadikoProxyKey), 'OLDKEY');
        expect(prefs.getString(PrefsService.kRadikoProxyKey), isNull);
      },
    );

    test('keystore value wins over a stale legacy value', () async {
      SharedPreferences.setMockInitialValues({
        PrefsService.kRadikoProxyKey: 'OLD',
      });
      final prefs = await PrefsService.create();
      final store = MemorySecureStore({SecureSettings.kRadikoProxyKey: 'NEW'});
      final s = await SecureSettings.load(store: store, prefs: prefs);
      expect(s.radikoProxyKey, 'NEW');
      expect(prefs.getString(PrefsService.kRadikoProxyKey), isNull);
    });

    test('set trims, empty deletes', () async {
      final store = MemorySecureStore();
      final s = await SecureSettings.load(store: store);
      await s.setSoundcloudAuthToken('  tok  ');
      expect(s.soundcloudAuthToken, 'tok');
      await s.setSoundcloudAuthToken('');
      expect(s.soundcloudAuthToken, '');
      expect(await store.read(SecureSettings.kSoundcloudAuthToken), isNull);
    });
  });

  group('RadikoApi with keystore key', () {
    test(
      'key from provider goes in ?k= and X-Proxy-Key; /health sends none',
      () async {
        final seen = <http.Request>[];
        final api = RadikoApi(
          httpClient: MockClient((req) async {
            seen.add(req);
            return http.Response(
              req.url.path.endsWith('/health')
                  ? '{"ok":true}'
                  : '{"areaId":"JP13"}',
              200,
            );
          }),
          keyProvider: () => 'SECRET',
        );
        expect(api.baseUrl, 'https://radiko-proxy.example.com/v1/radiko');
        await api.health();
        await api.area();
        expect(seen[0].headers.containsKey('X-Proxy-Key'), isFalse);
        expect(seen[0].url.queryParameters.containsKey('k'), isFalse);
        expect(seen[1].headers['X-Proxy-Key'], 'SECRET');
        expect(seen[1].url.queryParameters['k'], 'SECRET');
        expect(
          api.livePlaylistUrl('QRR').toString(),
          'https://radiko-proxy.example.com/v1/radiko/live/QRR/playlist.m3u8?k=SECRET',
        );
      },
    );
  });

  group('small fixes', () {
    test('humanBytes prints one unit', () {
      expect(StorageService.humanBytes(512), '512 B');
      expect(StorageService.humanBytes(1536), '1.5 KB');
      expect(StorageService.humanBytes(5 * 1024 * 1024), '5.0 MB');
      expect(StorageService.humanBytes(300 * 1024 * 1024), '300 MB');
    });

    test('artUriFor: local cover paths become file:// URIs', () {
      expect(AudioPlaybackHandler.artUriFor(null), isNull);
      expect(
        AudioPlaybackHandler.artUriFor('/data/covers/a.jpg')!.scheme,
        'file',
      );
      expect(
        AudioPlaybackHandler.artUriFor('https://x/y.png').toString(),
        'https://x/y.png',
      );
    });
  });
}
