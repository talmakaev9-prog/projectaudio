/// Phone storage and removable volumes (SD cards, USB drives).
///
/// Android lets every app read audio on any volume (READ_MEDIA_AUDIO) and
/// write inside its own folder on each volume (`<volume>/Android/data/<app>/
/// files`). Writing anywhere else on an SD card needs "All files access"
/// (MANAGE_EXTERNAL_STORAGE), which the user grants in system settings.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Primary shared storage on Android.
const phoneStorageRoot = '/storage/emulated/0';

class StorageVolume {
  const StorageVolume({
    required this.path,
    required this.label,
    required this.removable,
    this.appDir,
  });

  /// Volume root, e.g. `/storage/emulated/0` or `/storage/1A2B-3C4D`.
  final String path;
  final String label;
  final bool removable;

  /// This app's private folder on the volume (always writable; removed
  /// when the app is uninstalled).
  final String? appDir;

  /// Where downloads go on this volume when the app may only use its own
  /// folder there.
  String? get appMediaDir =>
      appDir == null ? null : p.join(appDir!, 'ProjectAudio');
}

/// All mounted volumes, phone storage first. Empty on non-Android hosts.
Future<List<StorageVolume>> storageVolumes() async {
  if (!Platform.isAndroid) return const [];
  final out = <StorageVolume>[];
  final seen = <String>{};
  try {
    final dirs = await getExternalStorageDirectories() ?? const <Directory>[];
    var sd = 0;
    for (final d in dirs) {
      final i = d.path.indexOf('/Android/data/');
      if (i <= 0) continue;
      final root = d.path.substring(0, i);
      if (!seen.add(root)) continue;
      final removable = root != phoneStorageRoot;
      if (removable) sd++;
      out.add(
        StorageVolume(
          path: root,
          label: removable
              ? (sd == 1 ? 'SD card' : 'SD card $sd')
              : 'Phone storage',
          removable: removable,
          appDir: d.path,
        ),
      );
    }
  } catch (_) {
    /* path_provider unavailable */
  }
  // Volumes path_provider doesn't report (e.g. some USB drives).
  try {
    for (final e in Directory('/storage').listSync()) {
      final name = p.basename(e.path);
      if (e is! Directory || name == 'emulated' || name == 'self') continue;
      if (seen.add(e.path)) {
        out.add(
          StorageVolume(
            path: e.path,
            label: 'External drive ($name)',
            removable: true,
          ),
        );
      }
    }
  } catch (_) {}
  if (seen.add(phoneStorageRoot) && Directory(phoneStorageRoot).existsSync()) {
    out.insert(
      0,
      const StorageVolume(
        path: phoneStorageRoot,
        label: 'Phone storage',
        removable: false,
      ),
    );
  }
  out.sort((a, b) => a.removable == b.removable ? 0 : (a.removable ? 1 : -1));
  return out;
}

/// The volume [path] lives on (null when unknown).
StorageVolume? volumeOf(String path, List<StorageVolume> volumes) {
  StorageVolume? best;
  for (final v in volumes) {
    if (p.equals(v.path, path) || p.isWithin(v.path, path)) {
      if (best == null || v.path.length > best.path.length) best = v;
    }
  }
  return best;
}

/// Friendly display of a path: "SD card/Music" instead of
/// "/storage/1A2B-3C4D/Music".
String displayPath(String path, List<StorageVolume> volumes) {
  final v = volumeOf(path, volumes);
  if (v == null) return path;
  final rel = p.relative(path, from: v.path);
  return rel == '.' ? v.label : '${v.label}/$rel';
}
