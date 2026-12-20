import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/downloads/domain/media_downloader.dart';
import 'package:projectaudio/features/downloads/domain/ytdlp_args.dart';

/// Value following [flag] in [args] (or null).
String? valueOf(List<String> args, String flag) {
  final i = args.indexOf(flag);
  return (i < 0 || i + 1 >= args.length) ? null : args[i + 1];
}

/// Every value given for a repeated [flag].
List<String> valuesOf(List<String> args, String flag) => [
  for (var i = 0; i < args.length - 1; i++)
    if (args[i] == flag) args[i + 1],
];

void main() {
  group('detectSite / extractFirstUrl', () {
    test('YouTube hosts', () {
      for (final u in [
        'https://www.youtube.com/watch?v=abc',
        'https://youtu.be/abc',
        'https://music.youtube.com/watch?v=abc',
        'https://m.youtube.com/playlist?list=PL1',
      ]) {
        expect(detectSite(u), MediaSite.youtube, reason: u);
      }
    });

    test('SoundCloud hosts', () {
      expect(detectSite('https://soundcloud.com/a/b'), MediaSite.soundcloud);
      expect(detectSite('https://m.soundcloud.com/a'), MediaSite.soundcloud);
      expect(detectSite('https://on.soundcloud.com/xyz'), MediaSite.soundcloud);
    });

    test('lookalike hosts are not matched', () {
      expect(detectSite('https://notyoutube.com/watch'), MediaSite.other);
      expect(detectSite('https://soundcloud.com.evil.io/x'), MediaSite.other);
      expect(detectSite('not a url'), MediaSite.other);
    });

    test(
      'first URL is pulled out of shared text, trailing punctuation dropped',
      () {
        expect(
          extractFirstUrl('Listen: https://soundcloud.com/a/b. So good!'),
          'https://soundcloud.com/a/b',
        );
        expect(extractFirstUrl('no link here'), isNull);
      },
    );
  });

  group('common', () {
    test('prints final paths to the given file', () {
      final a = YtDlpArgs.common(printFile: '/tmp/p.txt');
      final i = a.indexOf('--print-to-file');
      expect(a.sublist(i, i + 3), [
        '--print-to-file',
        'after_move:filepath',
        '/tmp/p.txt',
      ]);
      expect(
        a,
        containsAll(['--newline', '--no-overwrites', '--windows-filenames']),
      );
    });
  });

  group('YouTube preset', () {
    List<String> yt(
      AudioFormatChoice f, {
      String? formatId,
      bool playlist = false,
    }) => YtDlpArgs.youtube(
      outputDir: '/data/YouTube',
      printFile: '/tmp/p',
      format: f,
      formatId: formatId,
      wholePlaylist: playlist,
    );

    test(
      'output template goes to the YouTube folder with playlist subfolder',
      () {
        expect(
          valueOf(yt(AudioFormatChoice.best), '-o'),
          '/data/YouTube/%(playlist|)s/%(title)s [%(id)s].%(ext)s',
        );
      },
    );

    test('best keeps the original container', () {
      final a = yt(AudioFormatChoice.best);
      expect(valueOf(a, '-f'), 'bestaudio/best');
      expect(a, contains('-x'));
      expect(a, isNot(contains('--audio-format')));
      expect(a, isNot(contains('--embed-thumbnail')));
    });

    test('mp3 converts at best VBR and embeds cover', () {
      final a = yt(AudioFormatChoice.mp3);
      expect(valueOf(a, '--audio-format'), 'mp3');
      expect(valueOf(a, '--audio-quality'), '0');
      expect(a, contains('--embed-thumbnail'));
      expect(a, contains('--embed-metadata'));
    });

    test('m4a prefers native m4a streams', () {
      final a = yt(AudioFormatChoice.m4a);
      expect(valueOf(a, '-f'), 'bestaudio[ext=m4a]/bestaudio/best');
      expect(valueOf(a, '--audio-format'), 'm4a');
    });

    test('cover kept as <id>.jpg for every format', () {
      for (final f in AudioFormatChoice.values) {
        final a = YtDlpArgs.youtube(
          outputDir: '/data/YouTube',
          printFile: '/tmp/p',
          format: f,
          coversDir: '/cache/covers',
        );
        expect(a, contains('--write-thumbnail'));
        expect(a, contains('thumbnail:/cache/covers/%(id)s.%(ext)s'));
        expect(valueOf(a, '--convert-thumbnails'), 'jpg');
        expect(valueOf(a, '-o'), startsWith('/data/YouTube/'));
      }
    });

    test('opus skips thumbnail embedding (needs mutagen)', () {
      final a = yt(AudioFormatChoice.opus);
      expect(valueOf(a, '--audio-format'), 'opus');
      expect(a, isNot(contains('--embed-thumbnail')));
    });

    test('pinned format id overrides the selector', () {
      expect(valueOf(yt(AudioFormatChoice.mp3, formatId: '251'), '-f'), '251');
    });

    test('playlist toggle', () {
      expect(yt(AudioFormatChoice.best), contains('--no-playlist'));
      expect(
        yt(AudioFormatChoice.best, playlist: true),
        contains('--yes-playlist'),
      );
    });
  });

  group('SoundCloud preset (scdl port)', () {
    test('profile detection', () {
      expect(
        YtDlpArgs.isSoundCloudProfile('https://soundcloud.com/quanta-uk'),
        isTrue,
      );
      expect(
        YtDlpArgs.isSoundCloudProfile('https://soundcloud.com/quanta-uk/'),
        isTrue,
      );
      expect(
        YtDlpArgs.isSoundCloudProfile(
          'https://soundcloud.com/jumpstreetpsy/low-extender',
        ),
        isFalse,
      );
      expect(
        YtDlpArgs.isSoundCloudProfile('https://soundcloud.com/discover'),
        isFalse,
      );
    });

    test('scope maps to scdl -t/-f/-r/-p URL suffixes on profiles only', () {
      const p = 'https://soundcloud.com/kobiblastoyz';
      expect(YtDlpArgs.soundcloudUrl(p, SoundCloudScope.all), p);
      expect(YtDlpArgs.soundcloudUrl(p, SoundCloudScope.likes), '$p/likes');
      expect(
        YtDlpArgs.soundcloudUrl('$p/', SoundCloudScope.uploads),
        '$p/tracks',
      );
      expect(YtDlpArgs.soundcloudUrl(p, SoundCloudScope.reposts), '$p/reposts');
      expect(YtDlpArgs.soundcloudUrl(p, SoundCloudScope.playlists), '$p/sets');
      const track = 'https://soundcloud.com/jumpstreetpsy/low-extender';
      expect(YtDlpArgs.soundcloudUrl(track, SoundCloudScope.likes), track);
    });

    test(
      'defaults match scdl: aac/mp3 only, remux aac, tags, extractor lock',
      () {
        final a = YtDlpArgs.soundcloud(
          outputDir: '/data/SoundCloud',
          printFile: '/tmp/p',
          options: const SoundCloudOptions(),
          archivePath: '/data/SoundCloud/.scdl-archive.txt',
        );
        // Go+ 30-second previews are never selected.
        expect(valueOf(a, '-f'), 'ba[format_id!*=preview]');
        expect(
          valueOf(a, '--extractor-args'),
          'soundcloud:formats=*_aac,*_mp3',
        );
        expect(valueOf(a, '--remux-video'), 'aac>m4a');
        expect(valueOf(a, '--use-extractors'), 'soundcloud.*');
        expect(a, containsAll(['--embed-metadata', '--embed-thumbnail']));
        expect(valuesOf(a, '--parse-metadata'), [
          '%(playlist)s:%(meta_album)s',
          '%(playlist_uploader)s:%(meta_album_artist)s',
          '%(playlist_index)s:%(meta_track)s',
        ]);
        expect(
          valueOf(a, '--download-archive'),
          '/data/SoundCloud/.scdl-archive.txt',
        );
        expect(
          valueOf(a, '-o'),
          '/data/SoundCloud/%(playlist|)s/%(playlist_index&{}. |)s%(uploader)s - %(title)s.%(ext)s',
        );
        expect(a, isNot(contains('--username')));
      },
    );

    test(
      'options: opus, mp3-only, no album tags, artist from title, offset',
      () {
        final a = YtDlpArgs.soundcloud(
          outputDir: '/sc',
          printFile: '/tmp/p',
          options: const SoundCloudOptions(
            preferOpus: true,
            onlyMp3: true,
            albumTags: false,
            artistFromTitle: true,
            onlyNew: false,
            startAt: 5,
          ),
          archivePath: '/sc/.a',
        );
        expect(
          valueOf(a, '--extractor-args'),
          'soundcloud:formats=*_aac,*_opus,*_mp3',
        );
        expect(valueOf(a, '-f'), 'ba[format_id!*=preview][format_id*=mp3]');
        expect(valuesOf(a, '--parse-metadata'), hasLength(1));
        expect(valuesOf(a, '--parse-metadata').single, contains('meta_artist'));
        expect(valueOf(a, '--playlist-items'), '5:');
        expect(a, isNot(contains('--download-archive')));
      },
    );

    test('auth token becomes yt-dlp oauth login (scdl --auth-token)', () {
      final a = YtDlpArgs.soundcloud(
        outputDir: '/sc',
        printFile: '/tmp/p',
        options: const SoundCloudOptions(),
        authToken: 'TOKEN',
      );
      expect(valueOf(a, '--username'), 'oauth');
      expect(valueOf(a, '--password'), 'TOKEN');
    });
  });

  group('info', () {
    test('flat, capped, single JSON; SoundCloud adds auth when present', () {
      final yt = YtDlpArgs.info(site: MediaSite.youtube);
      expect(yt, containsAll(['--dump-single-json', '--flat-playlist']));
      expect(valueOf(yt, '--playlist-end'), '100');
      final sc = YtDlpArgs.info(
        site: MediaSite.soundcloud,
        soundcloudAuthToken: 'T',
      );
      expect(valueOf(sc, '--password'), 'T');
    });
  });
}
