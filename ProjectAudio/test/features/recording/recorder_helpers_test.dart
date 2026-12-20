import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/recording/application/recorder.dart';

void main() {
  group('audioExtension', () {
    test('content type wins', () {
      expect(audioExtension(const [], contentType: 'audio/mpeg'), 'mp3');
      expect(audioExtension(const [], contentType: 'audio/aacp'), 'aac');
      expect(audioExtension(const [], contentType: 'application/ogg'), 'ogg');
      expect(audioExtension(const [], contentType: 'video/MP2T'), 'ts');
    });

    test('magic bytes: ADTS, MPEG audio, TS, Ogg, ID3-prefixed AAC', () {
      expect(audioExtension(const [0xff, 0xf1, 0x50]), 'aac');
      expect(audioExtension(const [0xff, 0xfb, 0x90]), 'mp3');
      expect(audioExtension(const [0x47, 0x40, 0x00]), 'ts');
      expect(audioExtension('OggS'.codeUnits), 'ogg');
      // "ID3" header with a 2-byte tag, then an ADTS frame.
      expect(
        audioExtension(const [
          0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 2, 0, 0, //
          0xff, 0xf1,
        ]),
        'aac',
      );
    });
  });

  group('HlsPlaylist', () {
    final base = Uri.parse(
      'https://radio.example.com/v1/radiko/live/TBS/playlist.m3u8?k=KEY',
    );

    test('master playlist → variant keeps the proxy key', () {
      final pl = HlsPlaylist.parse(
        '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=48000\nchunklist.m3u8\n',
        base,
      );
      expect(
        pl.variants.single.toString(),
        'https://radio.example.com/v1/radiko/live/TBS/chunklist.m3u8?k=KEY',
      );
      expect(pl.segments, isEmpty);
    });

    test('media playlist: segments, target duration, end list', () {
      final pl = HlsPlaylist.parse(
        '#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nseg1.aac\n'
        '#EXTINF:5,\nhttps://cdn.other.com/seg2.aac\n#EXT-X-ENDLIST\n',
        base,
      );
      expect(pl.targetDuration, 5);
      expect(pl.ended, isTrue);
      expect(pl.segments.first.queryParameters['k'], 'KEY');
      // Other hosts never receive the key.
      expect(pl.segments.last.toString(), 'https://cdn.other.com/seg2.aac');
    });

    test('fMP4 playlists are flagged', () {
      final pl = HlsPlaylist.parse(
        '#EXTM3U\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:4,\na.m4s\n',
        base,
      );
      expect(pl.usesFmp4, isTrue);
    });
  });
}
