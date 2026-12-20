/// Local music scanner: discovers audio files under the configured folders,
/// extracts embedded metadata (tags + cover art) and upserts them into the
/// track library.
///
/// Design notes:
/// - Incremental: a file is only re-parsed when its size or mtime changed
///   since the last scan (rows in `tracks` already carry both).
/// - Cover art is cached to disk (`<cache>/covers/<sha1>.<ext>`); the cache
///   key is derived from the picture bytes, so identical covers across files
///   are stored once.
/// - Parsing runs off the UI isolate via [compute]; a file that fails to
///   parse (corrupted tags) is skipped, not fatal.
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;

import '../../core/constants.dart';
import '../../core/services/prefs_service.dart';
import '../../core/services/storage_service.dart';
import '../../core/services/storage_volumes.dart';
import '../repositories/track_repository.dart';

/// Result of one scan run.
class ScanResult {
  const ScanResult({
    this.scanned = 0,
    this.insertedOrUpdated = 0,
    this.skippedUnchanged = 0,
    this.failed = 0,
    this.removedMissing = 0,
    this.roots = const [],
  });

  /// Audio files found under the scan roots.
  final int scanned;

  /// Rows inserted or refreshed in the DB.
  final int insertedOrUpdated;

  /// Files whose size+mtime matched the DB row (no re-parse needed).
  final int skippedUnchanged;

  /// Files whose metadata could not be read (corrupted/unknown tags).
  final int failed;

  /// Library rows deleted because their file vanished.
  final int removedMissing;

  /// Roots that were scanned.
  final List<String> roots;
}

/// Extracted metadata for one file, ready to hand to [TrackRepository].
class ScannedTrack {
  ScannedTrack({
    required this.path,
    required this.sizeBytes,
    required this.dateModifiedMs,
    required this.metadata,
  });

  final String path;
  final int sizeBytes;
  final int dateModifiedMs;
  TrackMetadata metadata;
}

/// Parses one file on a background isolate. Returns null when the file has no
/// readable tags or is not a supported container.
///
/// With `coversDir` set, the front cover is also written there (named by the
/// SHA-1 of its bytes, so identical covers are stored once). Hashing and
/// writing the picture happen here, not on the UI isolate: a big library
/// used to stall the UI for seconds while covers were cached.
ScannedTrack? _parseTrackIsolate(Map<String, Object?> args) {
  final path = args['path'] as String;
  final coversDir = args['coversDir'] as String?;
  try {
    final file = File(path);
    final stat = file.statSync();
    final meta = readMetadata(file, getImage: coversDir != null);
    return ScannedTrack(
      path: path,
      sizeBytes: stat.size,
      dateModifiedMs: stat.modified.millisecondsSinceEpoch,
      metadata: TrackMetadata(
        title: _clean(meta.title) ?? p.withoutExtension(p.basename(path)),
        artist: _clean(meta.artist) ?? _clean(meta.albumArtist),
        album: _clean(meta.album),
        genre: meta.genres.isNotEmpty ? _clean(meta.genres.first) : null,
        trackNumber: meta.trackNumber,
        discNumber: meta.discNumber,
        year: meta.year?.year,
        durationMs: meta.duration?.inMilliseconds,
        coverPath: coversDir == null ? null : _writeCover(coversDir, meta),
      ),
    );
  } on MetadataParserException {
    return null; // corrupted or unsupported tags
  } catch (_) {
    return null; // NoMetadataParserException, IO errors, etc.
  }
}

/// Writes the front cover of [meta] to `<coversDir>/<sha1>.<ext>` (once)
/// and returns that path; null when there is no picture. Never throws.
String? _writeCover(String coversDir, AudioMetadata meta) {
  try {
    final picture = MusicScanner._frontCover(meta.pictures);
    if (picture == null || picture.bytes.isEmpty) return null;
    final hash = sha1.convert(picture.bytes).toString();
    final target = File(
      p.join(coversDir, '$hash.${MusicScanner._extFromMime(picture.mimetype)}'),
    );
    if (!target.existsSync()) {
      target.parent.createSync(recursive: true);
      target.writeAsBytesSync(picture.bytes, flush: true);
    }
    return target.path;
  } catch (_) {
    return null; // cover extraction is best-effort
  }
}

String? _clean(String? s) {
  final t = s?.trim();
  return (t == null || t.isEmpty) ? null : t;
}

/// Resolves symbolic links (e.g. `/sdcard` → `/storage/emulated/0`).
/// Returns [path] unchanged when it can't be resolved.
String canonicalPath(String path) {
  try {
    return Directory(path).existsSync()
        ? Directory(path).resolveSymbolicLinksSync()
        : File(path).resolveSymbolicLinksSync();
  } catch (_) {
    return path;
  }
}

class MusicScanner {
  MusicScanner({
    required TrackRepository tracks,
    required PrefsService prefs,
    StorageService? storage,
    Future<List<String>> Function()? mediaIndex,
    Future<List<StorageVolume>> Function()? volumes,
  }) : _tracks = tracks,
       _prefs = prefs,
       _storage = storage ?? StorageService.instance,
       _mediaIndex = mediaIndex ?? mediaStoreAudioFiles,
       _volumes = volumes ?? storageVolumes;

  final TrackRepository _tracks;
  final PrefsService _prefs;
  final StorageService _storage;

  /// Audio paths from Android's media index (all volumes).
  final Future<List<String>> Function() _mediaIndex;

  /// Mounted volumes; removable ones (SD cards) are scanned automatically.
  final Future<List<StorageVolume>> Function() _volumes;

  /// True while a scan is running (UI can show progress/disable the button).
  bool _running = false;
  bool get isRunning => _running;

  // ------------------------------------------------------------ roots

  /// Scan roots: user-configured folders (prefs) plus the app's own music,
  /// podcasts, recordings, YouTube and SoundCloud directories. Deduplicated.
  Future<List<String>> scanRoots() async {
    final dirs = <String>[
      ..._prefs.getStringList(PrefsService.kScanFolders),
      ...await _storage.mediaDirs(),
    ];
    // One spelling per folder: /sdcard/… and /storage/self/primary/… are
    // links to /storage/emulated/0/…; without this the same file would be
    // added to the library twice under two paths.
    final seen = <String>{};
    final unique = [
      for (final d in dirs.map(canonicalPath))
        if (seen.add(d)) d,
    ];
    // A root inside another root would be scanned twice.
    return [
      for (final d in unique)
        if (!unique.any((o) => o != d && p.isWithin(o, d))) d,
    ];
  }

  Future<void> addScanRoot(String path) async {
    final roots = await scanRoots();
    if (!roots.contains(path)) {
      await _prefs.setStringList(PrefsService.kScanFolders, [
        ..._prefs.getStringList(PrefsService.kScanFolders),
        path,
      ]);
    }
  }

  Future<void> removeScanRoot(String path) async {
    await _prefs.setStringList(
      PrefsService.kScanFolders,
      _prefs
          .getStringList(PrefsService.kScanFolders)
          .where((r) => r != path)
          .toList(),
    );
  }

  // ------------------------------------------------------------ scanning

  /// Scans all roots. [prune] deletes library rows whose files vanished
  /// (only meaningful for a full scan of the same roots).
  Future<ScanResult> scan({bool prune = true}) async {
    if (_running) return const ScanResult();
    _running = true;
    try {
      final roots = await scanRoots();
      final existing = {for (final t in await _tracks.getAll()) t.path: t};
      // SD cards / USB drives count as scan roots without being added by
      // hand. Their files come from MediaStore (below), not a folder walk.
      final cards = [
        for (final v in await _volumes())
          if (v.removable) v.path,
      ];

      var scanned = 0, skipped = 0, failed = 0;
      final changedPaths = <String>[];
      final walked = <String>{};

      /// Counts [path] and queues it when new or changed since last scan.
      Future<void> consider(String path) async {
        if (!walked.add(path)) return;
        scanned++;
        try {
          // Async stat: the syscall runs on the IO pool, so walking a big
          // library no longer blocks the UI isolate.
          final stat = await File(path).stat();
          if (stat.type == FileSystemEntityType.notFound) {
            failed++; // listed by MediaStore but gone / unreadable
            return;
          }
          final row = existing[path];
          if (row != null &&
              row.sizeBytes == stat.size &&
              row.dateModifiedMs == stat.modified.millisecondsSinceEpoch) {
            skipped++;
            return;
          }
          changedPaths.add(path);
        } catch (_) {
          failed++; // vanished mid-scan or unreadable stat
        }
      }

      for (final root in roots) {
        final dir = Directory(root);
        if (!dir.existsSync()) continue; // user folder removed/unmounted
        // Unreadable sub-folders (common in shared storage) emit error
        // events; skip them instead of aborting the whole scan.
        await for (final entity
            in dir
                .list(recursive: true, followLinks: false)
                .handleError((Object _) {})) {
          if (entity is! File || !AppConstants.isAudioFile(entity.path))
            continue;
          // Hidden files / folders: the undo-delete trash (.pa-trash),
          // Android's own trashed media (.trashed-…), thumbnails.
          if (isHiddenUnder(entity.path, root)) continue;
          await consider(entity.path);
        }
      }

      // Android's media index: every SD-card song, plus anything inside a
      // scan root that the folder walk couldn't list (scoped storage on
      // Android 11+ hides some folders from a plain directory listing).
      for (final path in await _mediaIndex()) {
        if (!AppConstants.isAudioFile(path)) continue;
        final card = cards.where((c) => p.isWithin(c, path)).firstOrNull;
        final root = card ?? roots.where((r) => p.isWithin(r, path)).firstOrNull;
        if (root == null) continue; // phone storage outside your folders
        if (isHiddenUnder(path, root)) continue;
        // The card's Android/ folder holds other apps' private files (this
        // app's own storage folder there is a root, so it stays in).
        final inRoot = roots.any((r) => p.isWithin(r, path));
        if (card != null &&
            !inRoot &&
            p.split(p.relative(path, from: card)).first == 'Android') {
          continue;
        }
        await consider(path);
      }

      // Parse changed files (tags + cover) off the UI isolate.
      final parsedByPath = <String, ScannedTrack>{};
      for (final r in await _parseAll(changedPaths)) {
        if (r == null) {
          failed++;
        } else {
          parsedByPath[r.path] = r;
        }
      }

      var upserted = 0;
      if (parsedByPath.isNotEmpty) {
        upserted = await _tracks.upsertTracks(
          parsedByPath.values.map((s) => s.path).toList(),
          metadata: {
            for (final e in parsedByPath.entries) e.key: e.value.metadata,
          },
        );
      }

      // Files that changed but failed to parse keep their old row (upsert is
      // not called for them), so nothing breaks.

      var removed = 0;
      if (prune) {
        removed = (await _tracks.pruneMissing()).length;
        // Songs from a folder the user removed from the scan list.
        for (final t in existing.values) {
          final inRoot = [
            ...roots,
            ...cards,
          ].any((r) => p.isWithin(r, t.path));
          if (!inRoot && File(t.path).existsSync()) {
            await _tracks.deleteById(t.id);
            removed++;
          }
        }
      }

      return ScanResult(
        scanned: scanned,
        insertedOrUpdated: upserted,
        skippedUnchanged: skipped,
        failed: failed,
        removedMissing: removed,
        roots: [...roots, ...cards],
      );
    } finally {
      _running = false;
    }
  }

  /// Adds or refreshes just [paths] in the library (new downloads), without
  /// walking every music folder. Returns how many rows were written.
  ///
  /// The download queue calls this after each saved file. It used to run a
  /// full [scan], which stat'ed every file in the library on the UI isolate
  /// after every playlist video and froze radio / podcast browsing.
  Future<int> indexFiles(List<String> paths) async {
    final audio = [
      for (final path in paths)
        if (AppConstants.isAudioFile(path)) path,
    ];
    if (audio.isEmpty) return 0;
    final parsed = [
      for (final r in await _parseAll(audio))
        if (r != null) r,
    ];
    if (parsed.isEmpty) return 0;
    return _tracks.upsertTracks(
      [for (final s in parsed) s.path],
      metadata: {for (final s in parsed) s.path: s.metadata},
    );
  }

  /// Parses [paths] eight at a time on background isolates and fills in
  /// YouTube covers for files without an embedded picture.
  Future<List<ScannedTrack?>> _parseAll(List<String> paths) async {
    if (paths.isEmpty) return const [];
    final cache = (await _storage.cacheDir()).path;
    final coversDir = p.join(cache, 'covers');
    final youtubeCovers = p.join(cache, AppConstants.youtubeCoversDirName);
    const batchSize = 8;
    final out = <ScannedTrack?>[];
    for (var i = 0; i < paths.length; i += batchSize) {
      final batch = paths.sublist(i, math.min(i + batchSize, paths.length));
      out.addAll(
        await Future.wait(batch.map((path) => _parseOne(path, coversDir))),
      );
    }
    for (final s in out) {
      if (s == null || s.metadata.coverPath != null) continue;
      final yt = youtubeCoverFor(s.path, youtubeCovers);
      if (yt != null) s.metadata = s.metadata.withCover(yt);
    }
    return out;
  }

  Future<ScannedTrack?> _parseOne(String path, String coversDir) async {
    try {
      return await compute(_parseTrackIsolate, <String, Object?>{
        'path': path,
        'coversDir': coversDir,
      });
    } catch (_) {
      return null; // isolate spawn failure etc. — treat as parse failure
    }
  }

  // ------------------------------------------------------------ cover art

  static Picture? _frontCover(List<Picture> pictures) {
    for (final pic in pictures) {
      if (pic.pictureType == PictureType.coverFront) return pic;
    }
    return pictures.isEmpty ? null : pictures.first;
  }

  static String _extFromMime(String mime) {
    switch (mime.toLowerCase()) {
      case 'image/png':
        return 'png';
      case 'image/webp':
        return 'webp';
      case 'image/gif':
        return 'gif';
      case 'image/bmp':
        return 'bmp';
      default:
        return 'jpg';
    }
  }
}

final _youtubeId = RegExp(r'\[([A-Za-z0-9_-]{11})\](?: \(\d+\))?\.[^.]+$');

/// The cover saved with a YouTube download (`Title [<id>].m4a`), for
/// formats yt-dlp can't write a picture into (opus, webm).
String? youtubeCoverFor(String audioPath, String coversDir) {
  final m = _youtubeId.firstMatch(p.basename(audioPath));
  if (m == null) return null;
  final cover = File(p.join(coversDir, '${m.group(1)}.jpg'));
  return cover.existsSync() ? cover.path : null;
}

/// True when any part of [path] below [root] starts with a dot.
bool isHiddenUnder(String path, String root) =>
    p.split(p.relative(path, from: root)).any((part) => part.startsWith('.'));

/// Audio file paths from Android's MediaStore, on every volume (see
/// MediaIndex.kt). Empty on other platforms or without permission.
Future<List<String>> mediaStoreAudioFiles() async {
  if (!Platform.isAndroid) return const [];
  try {
    final list = await const MethodChannel(
      'projectaudio/media',
    ).invokeListMethod<String>('audioFiles');
    return list ?? const [];
  } catch (_) {
    return const []; // channel missing (headless start) or query failed
  }
}
