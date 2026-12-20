/// Storage layout: creates the app directories and reports sizes.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../constants.dart';

class StorageService {
  StorageService._();
  static final instance = StorageService._();

  Directory? _root;

  /// Root of app-managed storage (documents/projectaudio).
  Future<Directory> root() async {
    if (_root != null) return _root!;
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, AppConstants.appName));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    _root = dir;
    return dir;
  }

  // ---- user-chosen storage (first-launch setup / Settings) ----

  String? _externalRoot;
  String? _youtubeOverride;

  /// Where downloads, podcasts and recordings go. [storageRoot] null keeps
  /// everything in private app storage; [youtubeDir] overrides the YouTube
  /// folder only.
  void configure({String? storageRoot, String? youtubeDir}) {
    _externalRoot = (storageRoot == null || storageRoot.trim().isEmpty)
        ? null
        : storageRoot;
    _youtubeOverride = (youtubeDir == null || youtubeDir.trim().isEmpty)
        ? null
        : youtubeDir;
  }

  /// True when the user picked a shared folder for their files.
  bool get usesExternalStorage => _externalRoot != null;
  String? get externalRoot => _externalRoot;

  /// Root for user-visible media: the chosen storage folder, or private
  /// storage when none is set (or it can't be created).
  Future<Directory> mediaRoot() async {
    final ext = _externalRoot;
    if (ext != null) {
      try {
        final d = Directory(ext);
        if (!d.existsSync()) d.createSync(recursive: true);
        return d;
      } catch (_) {
        /* revoked / unmounted: fall back to private */
      }
    }
    return root();
  }

  Future<Directory> recordingsDir() async =>
      _ensure(await mediaRoot(), AppConstants.recordingsDirName);

  Future<Directory> podcastsDir() async =>
      _ensure(await mediaRoot(), AppConstants.podcastsDirName);

  Future<Directory> musicDir() async =>
      _ensure(await mediaRoot(), AppConstants.musicDirName);

  Future<Directory> youtubeDir() async {
    final o = _youtubeOverride;
    if (o != null) {
      try {
        final d = Directory(o);
        if (!d.existsSync()) d.createSync(recursive: true);
        return d;
      } catch (_) {}
    }
    return _ensure(await mediaRoot(), AppConstants.youtubeDirName);
  }

  Future<Directory> soundcloudDir() async =>
      _ensure(await mediaRoot(), AppConstants.soundcloudDirName);

  /// Every folder the app writes media to (scanned into the library). With a
  /// chosen storage folder, the old private folders are kept too so files
  /// downloaded before the switch stay in the library.
  Future<List<String>> mediaDirs() async {
    final dirs = <String>[
      (await musicDir()).path,
      (await podcastsDir()).path,
      (await recordingsDir()).path,
      (await youtubeDir()).path,
      (await soundcloudDir()).path,
    ];
    if (_externalRoot != null) {
      final priv = await root();
      for (final name in [
        AppConstants.musicDirName,
        AppConstants.podcastsDirName,
        AppConstants.recordingsDirName,
        AppConstants.youtubeDirName,
        AppConstants.soundcloudDirName,
      ]) {
        final d = Directory(p.join(priv.path, name));
        if (d.existsSync()) dirs.add(d.path);
      }
    }
    final seen = <String>{};
    return [
      for (final d in dirs)
        if (seen.add(d)) d,
    ];
  }

  /// Private scratch space (never in the user's storage folder).
  Future<Directory> cacheDir() async =>
      _ensure(await root(), AppConstants.cacheDirName);

  static Directory _ensure(Directory parent, String name) {
    final dir = Directory(p.join(parent.path, name));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// Total size in bytes of a directory tree (recursive).
  Future<int> dirSize(Directory dir) async {
    var total = 0;
    if (!dir.existsSync()) return total;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {}
      }
    }
    return total;
  }

  Future<int> recordingsSize() async => dirSize(await recordingsDir());
  Future<int> podcastsSize() async => dirSize(await podcastsDir());
  Future<int> youtubeSize() async => dirSize(await youtubeDir());
  Future<int> soundcloudSize() async => dirSize(await soundcloudDir());

  static String humanBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    double v = bytes / 1024;
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[i]}';
  }

  static String humanDuration(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60);
    if (h > 0)
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
