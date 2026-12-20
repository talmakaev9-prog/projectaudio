/// MusicScanner tests: real tiny MP3/FLAC fixtures written by the test, an
/// in-memory drift DB and a temp-dir StorageService.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:projectaudio/core/services/prefs_service.dart';
import 'package:projectaudio/core/services/storage_service.dart';
import 'package:projectaudio/core/services/storage_volumes.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/data/repositories/track_repository.dart';
import 'package:projectaudio/data/scanner/music_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------- fixtures

/// Minimal ID3v2.3 tag with TIT2/TPE1/TALB/TRCK/TCON/TYER frames + APIC.
Uint8List id3v2Tag({
  String title = '',
  String artist = '',
  String album = '',
  String track = '',
  String genre = '',
  String year = '',
  Uint8List? picture,
}) {
  final frames = <int>[];

  void textFrame(String id, String value) {
    if (value.isEmpty) return;
    final payload = <int>[0x00, ...value.codeUnits]; // encoding: latin-1
    frames
      ..addAll(id.codeUnits)
      ..addAll([
        (payload.length >> 24) & 0x7F,
        (payload.length >> 16) & 0x7F,
        (payload.length >> 8) & 0x7F,
        payload.length & 0x7F, // synchsafe size
        0,
        0,
      ])
      ..addAll(payload);
  }

  textFrame('TIT2', title);
  textFrame('TPE1', artist);
  textFrame('TALB', album);
  textFrame('TRCK', track);
  textFrame('TCON', genre);
  textFrame('TYER', year);

  if (picture != null) {
    final payload = <int>[
      0x00, // encoding: latin-1
      ...'image/png'.codeUnits,
      0x00,
      0x03, // picture type: front cover
      ...'cover'.codeUnits,
      0x00,
      ...picture,
    ];
    frames
      ..addAll('APIC'.codeUnits)
      ..addAll([
        (payload.length >> 24) & 0x7F,
        (payload.length >> 16) & 0x7F,
        (payload.length >> 8) & 0x7F,
        payload.length & 0x7F,
        0,
        0,
      ])
      ..addAll(payload);
  }

  // ID3v2.3 header: "ID3", ver 3.0, flags 0, synchsafe size.
  final header = <int>[
    ...'ID3'.codeUnits,
    0x03,
    0x00,
    0x00,
    (frames.length >> 21) & 0x7F,
    (frames.length >> 14) & 0x7F,
    (frames.length >> 7) & 0x7F,
    frames.length & 0x7F,
  ];
  return Uint8List.fromList([...header, ...frames]);
}

/// MPEG-1 Layer III, 128 kbps, 44.1 kHz frame header + zero padding.
Uint8List mpegFrame(int bytes) =>
    Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00, ...List.filled(bytes - 4, 0)]);

/// Minimal fLaC file: STREAMINFO (duration from total samples) + optional
/// VORBIS_COMMENT block.
Uint8List flacFile({
  int totalSamples = 44100 * 3, // 3 s at 44.1 kHz
  String title = '',
  String artist = '',
  String album = '',
  String trackNumber = '',
  String genre = '',
  String date = '',
}) {
  final comments = <int>[];

  void comment(String key, String value) {
    if (value.isEmpty) return;
    final kv = '$key=$value';
    comments
      ..addAll([
        kv.length & 0xFF,
        (kv.length >> 8) & 0xFF,
        (kv.length >> 16) & 0xFF,
        (kv.length >> 24) & 0xFF,
      ])
      ..addAll(kv.codeUnits);
  }

  comment('TITLE', title);
  comment('ARTIST', artist);
  comment('ALBUM', album);
  if (trackNumber.isNotEmpty) {
    comment('TRACKNUMBER', trackNumber);
  }
  comment('GENRE', genre);
  comment('DATE', date);

  final vendor = 'projectaudio-test';
  final count = _countComments(title, artist, album, trackNumber, genre, date);
  final vcBody = <int>[
    ...[
      vendor.length & 0xFF,
      (vendor.length >> 8) & 0xFF,
      (vendor.length >> 16) & 0xFF,
      (vendor.length >> 24) & 0xFF,
    ],
    ...vendor.codeUnits,
    ...[
      count & 0xFF,
      (count >> 8) & 0xFF,
      (count >> 16) & 0xFF,
      (count >> 24) & 0xFF,
    ], // comment count (LE uint32)
    ...comments,
  ];

  // STREAMINFO: minBlock(2) maxBlock(2) minFrame(3) maxFrame(3) then the
  // packed 64-bit field. We only need sampleRate=44100 and totalSamples.
  // Packed layout (big-endian bit fields, MSB first):
  //   16b minBlockSize | 16b maxBlockSize | 24b minFrameSize | 24b maxFrameSize
  //   1b reserved | 4b sampleRate(0=44.1k) | 3b channels-1 | 5b bps-1
  //   36b totalSamples.
  // STREAMINFO body: minBlock(2) maxBlock(2) minFrame(3) maxFrame(3) then
  // the packed 64-bit field (big-endian bit fields, MSB first):
  //   1b reserved | 4b sampleRate index (0=44.1k) | 3b channels-1 |
  //   5b bits-per-sample-1 | 36b total samples.
  final stream = <int>[
    0x10, 0x00, // min block size 4096
    0x10, 0x00, // max block size 4096
    0, 0, 0, // min frame size
    0, 0, 0, // max frame size
  ];
  // Packed 64-bit field: 20b sampleRate (literal Hz; index 0 would mean
  // 44.1 kHz but audio_metadata_reader reads the raw field) | 3b channels-1 |
  // 5b bps-1 | 36b total samples.
  final packed = (44100 << 44) | (1 << 41) | (11 << 36) | totalSamples;
  stream.addAll([
    (packed >> 56) & 0xFF,
    (packed >> 48) & 0xFF,
    (packed >> 40) & 0xFF,
    (packed >> 32) & 0xFF,
    (packed >> 24) & 0xFF,
    (packed >> 16) & 0xFF,
    (packed >> 8) & 0xFF,
    packed & 0xFF,
    ...List.filled(16, 0), // MD5 signature (real STREAMINFO is 34 bytes)
  ]);

  Uint8List block(int type, List<int> body, {bool last = false}) =>
      Uint8List.fromList([
        (last ? 0x80 : 0) | type,
        (body.length >> 16) & 0xFF,
        (body.length >> 8) & 0xFF,
        body.length & 0xFF,
        ...body,
      ]);

  return Uint8List.fromList([
    ...'fLaC'.codeUnits,
    ...block(0, stream),
    ...block(4, vcBody, last: true),
  ]);
}

int _countComments(
  String title,
  String artist,
  String album,
  String track,
  String genre,
  String date,
) {
  var n = 0;
  for (final v in [title, artist, album, track, genre, date]) {
    if (v.isNotEmpty) n++;
  }
  return n;
}

// ---------------------------------------------------------------- fakes

class FakePrefs implements PrefsService {
  FakePrefs([Map<String, Object>? initial]) : _store = {...?initial};
  final Map<String, Object> _store;

  @override
  String? getString(String key) => _store[key] as String?;
  @override
  Future<void> setString(String key, String value) async => _store[key] = value;
  @override
  int getInt(String key, {int fallback = 0}) => _store[key] as int? ?? fallback;
  @override
  Future<void> setInt(String key, int value) async => _store[key] = value;
  @override
  double getDouble(String key, {double fallback = 1.0}) =>
      _store[key] as double? ?? fallback;
  @override
  Future<void> setDouble(String key, double value) async => _store[key] = value;
  @override
  bool getBool(String key, {bool fallback = false}) =>
      _store[key] as bool? ?? fallback;
  @override
  Future<void> setBool(String key, bool value) async => _store[key] = value;
  @override
  List<String> getStringList(String key) =>
      (_store[key] as List?)?.cast<String>() ?? [];
  @override
  Future<void> setStringList(String key, List<String> value) async =>
      _store[key] = value;
  @override
  Future<void> remove(String key) async => _store.remove(key);
}

/// StorageService whose root is a temp dir (instance is a singleton with a
/// cached root, so we point path_provider at the temp dir instead).
class FakePathProviderPlatform extends PathProviderPlatform {
  FakePathProviderPlatform(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => p.join(root, 'tmp');
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getLibraryPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AppDatabase db;
  late TrackRepository tracks;
  late StorageService storage;
  late FakePrefs prefs;
  late MusicScanner scanner;

  late Directory appRoot;

  setUpAll(() async {
    // StorageService is a singleton that caches its root, so the temp dir
    // must be the same for every test in this file; each test starts with an
    // empty <tmp>/ProjectAudio instead.
    tmp = await Directory.systemTemp.createTemp('pa_scanner');
    appRoot = Directory(p.join(tmp.path, 'ProjectAudio'));
    PathProviderPlatform.instance = FakePathProviderPlatform(tmp.path);
  });

  tearDownAll(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  setUp(() async {
    if (appRoot.existsSync()) await appRoot.delete(recursive: true);
    await appRoot.create(recursive: true);
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    tracks = TrackRepository(db);
    storage = StorageService.instance;
    prefs = FakePrefs();
    scanner = MusicScanner(tracks: tracks, prefs: prefs, storage: storage);
  });

  tearDown(() async {
    await db.close();
  });

  Future<File> write(String rel, Uint8List bytes) async {
    final f = File(p.join(tmp.path, 'ProjectAudio', rel));
    await f.create(recursive: true);
    await f.writeAsBytes(bytes);
    return f;
  }

  group('scan', () {
    test('discovers audio files, extracts tags, caches cover', () async {
      final cover = Uint8List.fromList(List.generate(64, (i) => i * 3 % 256));
      await write(
        'Music/track1.mp3',
        Uint8List.fromList([
          ...id3v2Tag(
            title: 'First Song',
            artist: 'The Artist',
            album: 'Best Album',
            track: '3',
            genre: 'Rock',
            year: '2021',
            picture: cover,
          ),
          ...mpegFrame(417), // ~26 ms at 128 kbps
        ]),
      );
      await write(
        'Music/track2.flac',
        flacFile(
          title: 'Second Song',
          artist: 'The Artist',
          album: 'Best Album',
          trackNumber: '4/10',
          genre: 'Rock',
          date: '2021',
        ),
      );
      await write('Music/notes.txt', Uint8List.fromList([1, 2, 3]));

      final result = await scanner.scan();
      expect(result.scanned, 2); // .txt ignored
      expect(result.insertedOrUpdated, 2);
      expect(result.failed, 0);

      final all = await tracks.getAll();
      expect(all.length, 2);

      final mp3 = all.firstWhere((t) => t.path.endsWith('track1.mp3'));
      expect(mp3.title, 'First Song');
      expect(mp3.artist, 'The Artist');
      expect(mp3.album, 'Best Album');
      expect(mp3.trackNumber, 3);
      expect(mp3.genre, 'Rock');
      expect(mp3.year, 2021);
      expect(mp3.durationMs, isNotNull);
      expect(mp3.coverPath, isNotNull);
      expect(File(mp3.coverPath!).existsSync(), true);
      expect(p.extension(mp3.coverPath!), '.png');

      final flac = all.firstWhere((t) => t.path.endsWith('track2.flac'));
      expect(flac.title, 'Second Song');
      expect(flac.trackNumber, 4); // "4/10" -> 4
      expect(flac.durationMs, 3000);
    });

    test('untagged file falls back to filename as title', () async {
      await write('Music/plain.mp3', mpegFrame(417));
      final result = await scanner.scan();
      expect(result.failed, 0);
      final all = await tracks.getAll();
      expect(all.single.title, 'plain');
      expect(all.single.coverPath, isNull);
    });

    test('corrupted file counts as failed, others still scanned', () async {
      await write(
        'Music/good.mp3',
        Uint8List.fromList([...id3v2Tag(title: 'Good'), ...mpegFrame(417)]),
      );
      // .mp3 extension but garbage content -> NoMetadataParserException.
      await write('Music/bad.mp3', Uint8List.fromList(List.filled(64, 7)));

      final result = await scanner.scan();
      expect(result.scanned, 2);
      expect(result.failed, 1);
      expect(result.insertedOrUpdated, 1);
      final all = await tracks.getAll();
      expect(all.single.title, 'Good');
    });

    test('second scan skips unchanged files', () async {
      await write(
        'Music/a.mp3',
        Uint8List.fromList([...id3v2Tag(title: 'A'), ...mpegFrame(417)]),
      );

      final first = await scanner.scan();
      expect(first.insertedOrUpdated, 1);
      expect(first.skippedUnchanged, 0);

      final second = await scanner.scan();
      expect(second.scanned, 1);
      expect(second.skippedUnchanged, 1);
      expect(second.insertedOrUpdated, 0);

      // Touch the file (size change) -> re-parsed.
      final f = File(p.join(tmp.path, 'ProjectAudio/Music/a.mp3'));
      await f.writeAsBytes([...await f.readAsBytes(), 0]);
      final third = await scanner.scan();
      expect(third.skippedUnchanged, 0);
      expect(third.insertedOrUpdated, 1);
    });

    test('prune removes rows whose file vanished', () async {
      await write(
        'Music/a.mp3',
        Uint8List.fromList([...id3v2Tag(title: 'A'), ...mpegFrame(417)]),
      );
      await write(
        'Music/b.mp3',
        Uint8List.fromList([...id3v2Tag(title: 'B'), ...mpegFrame(417)]),
      );
      await scanner.scan();
      expect((await tracks.getAll()).length, 2);

      await File(p.join(tmp.path, 'ProjectAudio/Music/b.mp3')).delete();
      final result = await scanner.scan();
      expect(result.removedMissing, 1);
      final all = await tracks.getAll();
      expect(all.length, 1);
      expect(all.single.title, 'A');
    });

    test('re-scan preserves play count', () async {
      await write(
        'Music/a.mp3',
        Uint8List.fromList([...id3v2Tag(title: 'A'), ...mpegFrame(417)]),
      );
      await scanner.scan();
      var all = await tracks.getAll();
      await tracks.recordPlay(all.single.id);

      // Change the file so it gets re-upserted.
      final f = File(p.join(tmp.path, 'ProjectAudio/Music/a.mp3'));
      await f.writeAsBytes([...await f.readAsBytes(), 0]);
      await scanner.scan();

      all = await tracks.getAll();
      expect(all.single.playCount, 1);
    });
  });

  group('SD cards (media index)', () {
    test('songs on a removable volume are found without adding a folder',
        () async {
      final card = Directory(p.join(tmp.path, 'card'))..createSync();
      final song = File(p.join(card.path, 'Music', 'sd.mp3'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([
          ...id3v2Tag(title: 'From SD', artist: 'X'),
          ...mpegFrame(417),
        ]);
      final private = File(p.join(card.path, 'Android', 'data', 'x.mp3'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(mpegFrame(417));
      final outside = File(p.join(tmp.path, 'elsewhere', 'o.mp3'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(mpegFrame(417));
      final sd = MusicScanner(
        tracks: tracks,
        prefs: prefs,
        storage: storage,
        mediaIndex: () async => [song.path, private.path, outside.path],
        volumes: () async => [
          StorageVolume(path: card.path, label: 'SD card', removable: true),
        ],
      );

      final r = await sd.scan();
      final paths = (await tracks.getAll()).map((t) => t.path).toList();
      expect(paths, contains(song.path));
      expect(paths, isNot(contains(private.path))); // card's Android/
      expect(paths, isNot(contains(outside.path))); // not a root, not a card
      expect(r.roots, contains(card.path));

      // A second scan keeps the SD song (it counts as inside a root).
      await sd.scan();
      expect(
        (await tracks.getAll()).map((t) => t.path),
        contains(song.path),
      );
    });
  });

  group('scan roots', () {
    test('app dirs + user folders, deduplicated', () async {
      final musicDir = await storage.musicDir();
      await prefs.setStringList(PrefsService.kScanFolders, [
        musicDir.path, // duplicate of an app dir
        '/somewhere/else',
      ]);
      final roots = await scanner.scanRoots();
      // Roots are resolved to their real path (Windows expands 8.3 short
      // names like SCRAPP~1; Android resolves /sdcard).
      final music = canonicalPath(musicDir.path);
      expect(roots, contains(music));
      expect(roots, contains('/somewhere/else'));
      expect(roots.where((r) => r == music).length, 1);

      await scanner.addScanRoot('/third');
      expect(await scanner.scanRoots(), contains('/third'));
      await scanner.removeScanRoot('/third');
      expect(await scanner.scanRoots(), isNot(contains('/third')));
    });

    test('missing user folder does not crash the scan', () async {
      await prefs.setStringList(PrefsService.kScanFolders, ['/does/not/exist']);
      final result = await scanner.scan();
      expect(result.scanned, 0);
      expect(result.failed, 0);
    });
  });

  group('cover cache', () {
    test('identical covers are stored once (content-addressed)', () async {
      final cover = Uint8List.fromList(List.generate(32, (i) => i));
      await write(
        'Music/a.mp3',
        Uint8List.fromList([
          ...id3v2Tag(title: 'A', picture: cover),
          ...mpegFrame(417),
        ]),
      );
      await write(
        'Music/b.mp3',
        Uint8List.fromList([
          ...id3v2Tag(title: 'B', picture: cover),
          ...mpegFrame(417),
        ]),
      );

      await scanner.scan();
      final all = await tracks.getAll();
      final covers = all.map((t) => t.coverPath).toSet();
      expect(covers.length, 1); // same bytes -> same cache file
      final coversDir = Directory(
        p.join((await storage.cacheDir()).path, 'covers'),
      );
      expect(coversDir.listSync().length, 1);
    });
  });

  group('YouTube covers', () {
    test('found by the video id in the file name', () async {
      final dir = await Directory.systemTemp.createTemp('pa_ytcovers');
      addTearDown(() => dir.delete(recursive: true));
      File(p.join(dir.path, 'dQw4w9WgXcQ.jpg')).writeAsBytesSync([1]);

      expect(
        youtubeCoverFor('/m/Song [dQw4w9WgXcQ].opus', dir.path),
        p.join(dir.path, 'dQw4w9WgXcQ.jpg'),
      );
      expect(
        youtubeCoverFor('/m/Song [dQw4w9WgXcQ] (1).webm', dir.path),
        p.join(dir.path, 'dQw4w9WgXcQ.jpg'),
      );
      expect(youtubeCoverFor('/m/Song [aaaaaaaaaaa].opus', dir.path), isNull);
      expect(youtubeCoverFor('/m/Plain song.mp3', dir.path), isNull);
    });
  });
}
