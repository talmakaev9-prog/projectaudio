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

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:flutter/foundation.dart';

import '../../core/constants.dart';
import '../../core/services/prefs_service.dart';
import '../../core/services/storage_service.dart';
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
ScannedTrack? _parseTrackIsolate(Map<String, Object?> args) {
  final path = args['path'] as String;
  try {
    final file = File(path);
    final stat = file.statSync();
    final meta = readMetadata(file, getImage: true);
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
      ),
    );
  } on MetadataParserException {
    return null; // corrupted or unsupported tags
  } catch (_) {
    return null; // NoMetadataParserException, IO errors, etc.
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
  }) : _tracks = tracks,
       _prefs = prefs,
       _storage = storage ?? StorageService.instance;

  final TrackRepository _tracks;
  final PrefsService _prefs;
  final StorageService _storage;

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

      var scanned = 0, skipped = 0, failed = 0;
      final changedPaths = <String>[];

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
          scanned++;
          final path = entity.path;
          try {
            final stat = entity.statSync();
            final row = existing[path];
            if (row != null &&
                row.sizeBytes == stat.size &&
                row.dateModifiedMs == stat.modified.millisecondsSinceEpoch) {
              skipped++;
              continue;
            }
            changedPaths.add(path);
          } catch (_) {
            failed++; // vanished mid-scan or unreadable stat
          }
        }
      }

      // Parse changed files off the UI isolate, in small batches.
      const batchSize = 8;
      final parsedByPath = <String, ScannedTrack>{};
      for (var i = 0; i < changedPaths.length; i += batchSize) {
        final batch = changedPaths.sublist(
          i,
          (i + batchSize).clamp(0, changedPaths.length),
        );
        final results = await Future.wait(batch.map(_parseOne));
        for (final r in results) {
          if (r == null) {
            failed++;
            continue;
          }
          parsedByPath[r.path] = r;
        }
      }

      // Cache cover art (single re-read per file with pictures).
      final coversDir = Directory(
        p.join((await _storage.cacheDir()).path, 'covers'),
      );
      if (!coversDir.existsSync()) coversDir.createSync(recursive: true);
      final youtubeCovers = p.join(
        (await _storage.cacheDir()).path,
        AppConstants.youtubeCoversDirName,
      );
      for (final s in parsedByPath.values) {
        final coverPath =
            await _cacheCover(coversDir, s.path) ??
            youtubeCoverFor(s.path, youtubeCovers);
        if (coverPath != null) {
          s.metadata = TrackMetadata(
            title: s.metadata.title,
            artist: s.metadata.artist,
            album: s.metadata.album,
            genre: s.metadata.genre,
            trackNumber: s.metadata.trackNumber,
            discNumber: s.metadata.discNumber,
            year: s.metadata.year,
            durationMs: s.metadata.durationMs,
            coverPath: coverPath,
          );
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
          final inRoot = roots.any((r) => p.isWithin(r, t.path));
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
        roots: roots,
      );
    } finally {
      _running = false;
    }
  }

  Future<ScannedTrack?> _parseOne(String path) async {
    try {
      return await compute(_parseTrackIsolate, <String, Object?>{'path': path});
    } catch (_) {
      return null; // isolate spawn failure etc. — treat as parse failure
    }
  }

  // ------------------------------------------------------------ cover art

  /// Front-cover picture of [path], cached content-addressed under
  /// `<coversDir>/<sha1>.<ext>`. Returns the cache path or null when the file
  /// has no readable picture. Best-effort: never throws.
  Future<String?> _cacheCover(Directory coversDir, String path) async {
    try {
      final meta = readMetadata(File(path), getImage: true);
      final picture = _frontCover(meta.pictures);
      if (picture == null || picture.bytes.isEmpty) return null;
      final hash = sha1.convert(picture.bytes).toString();
      final target = File(
        p.join(coversDir.path, '$hash.${_extFromMime(picture.mimetype)}'),
      );
      if (!target.existsSync()) {
        await target.writeAsBytes(picture.bytes, flush: true);
      }
      return target.path;
    } catch (_) {
      return null; // cover extraction is best-effort
    }
  }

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
