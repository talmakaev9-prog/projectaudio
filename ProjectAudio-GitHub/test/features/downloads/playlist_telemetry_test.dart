import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:projectaudio/features/downloads/application/download_queue.dart';
import 'package:projectaudio/features/downloads/domain/media_downloader.dart';
import 'package:projectaudio/features/downloads/domain/ytdlp_args.dart';
import 'package:projectaudio/features/downloads/domain/ytdlp_output.dart';

void main() {
  test('item counter and stages from yt-dlp lines', () {
    expect(YtDlpOutput.itemCounter('[download] Downloading item 4 of 300'), (
      4,
      300,
    ));
    expect(YtDlpOutput.itemCounter('[download] Downloading video 2 of 9'), (
      2,
      9,
    ));
    expect(YtDlpOutput.itemCounter('[download]  10.0% of 3MiB'), isNull);

    expect(
      YtDlpOutput.stage('[youtube] abc: Downloading webpage'),
      'Fetching info',
    );
    expect(
      YtDlpOutput.stage('[ExtractAudio] Destination: a.mp3'),
      'Converting',
    );
    expect(
      YtDlpOutput.stage('[EmbedThumbnail] ffmpeg: Adding thumbnail'),
      'Adding tags and cover',
    );
    expect(
      YtDlpOutput.stage('[download] a.m4a has already been downloaded'),
      startsWith('Already'),
    );
  });

  test('playlist listing parses entries and placeholder titles', () {
    final l = parsePlaylistListing(
      'noise before json ${jsonEncode({
        'title': 'Mix',
        'entries': [
          {'id': 'a', 'title': 'A'},
          {'id': 'b', 'title': '[Deleted video]', 'url': 'https://youtu.be/b'},
          {'title': 'no id'},
        ],
      })}',
    );
    expect(l.title, 'Mix');
    expect(l.entries.map((e) => e.id), ['a', 'b']);
    expect(l.entries.first.url, 'https://www.youtube.com/watch?v=a');
    expect(l.entries.last.url, 'https://youtu.be/b');
    expect(l.entries.last.unavailable, isTrue);
  });

  test('playlist listing and filename prefix args', () {
    expect(
      YtDlpArgs.playlistListing(),
      containsAll(['--flat-playlist', '--yes-playlist']),
    );
    final args = YtDlpArgs.youtube(
      outputDir: '/s',
      printFile: '/p',
      format: AudioFormatChoice.best,
      filenamePrefix: '004 - ',
    );
    expect(
      args[args.indexOf('-o') + 1],
      '/s/%(playlist|)s/004 - %(title)s [%(id)s].%(ext)s',
    );
  });

  test('moveIntoPlace keeps sub-folders and never overwrites', () async {
    final tmp = await Directory.systemTemp.createTemp('pa_move');
    addTearDown(() => tmp.delete(recursive: true));
    final staging = p.join(tmp.path, 'staging');
    final dest = p.join(tmp.path, 'dest');
    final src = File(p.join(staging, 'List', 'song.m4a'))
      ..createSync(recursive: true)
      ..writeAsStringSync('new');
    File(p.join(dest, 'List', 'song.m4a'))
      ..createSync(recursive: true)
      ..writeAsStringSync('old');

    final moved = await moveIntoPlace(
      [src.path, '/elsewhere/x.mp3'],
      staging,
      dest,
    );
    expect(moved.first, p.join(dest, 'List', 'song (1).m4a'));
    expect(File(moved.first).readAsStringSync(), 'new');
    expect(src.existsSync(), isFalse);
    expect(moved.last, '/elsewhere/x.mp3'); // not in staging: unchanged
  });

  test('existingVideoIds finds saved videos for resume', () async {
    final tmp = await Directory.systemTemp.createTemp('pa_ids');
    addTearDown(() => tmp.delete(recursive: true));
    File(p.join(tmp.path, '004 - Song [dQw4w9WgXcQ].m4a')).createSync();
    File(p.join(tmp.path, 'notes.txt')).createSync();
    expect(existingVideoIds(tmp.path), {'dQw4w9WgXcQ'});
    expect(existingVideoIds(p.join(tmp.path, 'missing')), isEmpty);
  });

  test(
    'older nested "<name>/<name>/" playlist folders are flattened',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pa_flat');
      addTearDown(() => tmp.delete(recursive: true));
      final folder = p.join(tmp.path, 'yesyes');
      final nested = p.join(folder, 'yesyes');
      File(p.join(nested, '008 - A [zTPhw34V3rs].m4a'))
        ..createSync(recursive: true);
      File(p.join(nested, '009 - B [bbbbbbbbbbb].m4a')).createSync();
      File(p.join(folder, '009 - B [bbbbbbbbbbb].m4a')).createSync();

      // Nested files count as already downloaded (no re-download on resume).
      expect(existingVideoIds(folder), {'zTPhw34V3rs', 'bbbbbbbbbbb'});

      final moved = await flattenNestedPlaylistFolder(folder);
      expect(moved, {
        p.join(nested, '008 - A [zTPhw34V3rs].m4a'): p.join(
          folder,
          '008 - A [zTPhw34V3rs].m4a',
        ),
      });
      // The copy that already exists one level up is left for the duplicate
      // finder instead of being overwritten.
      expect(
        File(p.join(nested, '009 - B [bbbbbbbbbbb].m4a')).existsSync(),
        isTrue,
      );
    },
  );
}
