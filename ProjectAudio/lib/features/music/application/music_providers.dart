/// Library streams, scan state and the runtime-permission flow for Local
/// Music.
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/services/permissions.dart';
import '../../../core/services/prefs_service.dart';

export '../../../core/services/permissions.dart' show requestAudioPermission;
import '../../../data/db/app_database.dart';
import '../../../data/scanner/music_scanner.dart';
import '../../../main.dart'
    show musicScannerProvider, prefsProvider, trackRepositoryProvider;

final tracksProvider = StreamProvider<List<Track>>(
  (ref) => ref.watch(trackRepositoryProvider).watchAll(),
);

final playlistsProvider = StreamProvider<List<Playlist>>(
  (ref) => ref.watch(trackRepositoryProvider).watchPlaylists(),
);

/// The playlist songs were last added to, offered first and as a one-tap
/// "Add to …" in song menus.
final lastPlaylistIdProvider = StateProvider<int?>((ref) {
  final id = ref
      .watch(prefsProvider)
      .getInt(PrefsService.kLastPlaylistId, fallback: -1);
  return id < 0 ? null : id;
});

final lastPlaylistProvider = Provider<Playlist?>((ref) {
  final id = ref.watch(lastPlaylistIdProvider);
  if (id == null) return null;
  final all = ref.watch(playlistsProvider).valueOrNull ?? const <Playlist>[];
  return all.where((pl) => pl.id == id).firstOrNull;
});

final playlistTracksProvider = StreamProvider.family<List<Track>, int>(
  (ref, id) => ref.watch(trackRepositoryProvider).watchPlaylistTracks(id),
);

/// An album with its cover and tracks (grouped in memory from the library).
class AlbumGroup {
  AlbumGroup(this.name, this.artist, this.coverPath, this.tracks);
  final String name;
  final String? artist;
  final String? coverPath;
  final List<Track> tracks;
}

/// Tracks grouped by a key (artist or folder).
class TrackGroup {
  TrackGroup(this.name, this.tracks);
  final String name;
  final List<Track> tracks;
}

final albumsProvider = Provider<List<AlbumGroup>>((ref) {
  final tracks = ref.watch(tracksProvider).valueOrNull ?? const [];
  final map = <String, List<Track>>{};
  for (final t in tracks) {
    final album = t.album;
    if (album == null || album.isEmpty) continue;
    map.putIfAbsent(album, () => []).add(t);
  }
  final out = [
    for (final e in map.entries)
      AlbumGroup(
        e.key,
        e.value.map((t) => t.artist).whereType<String>().firstOrNull,
        e.value.map((t) => t.coverPath).whereType<String>().firstOrNull,
        sortAlbumTracks(e.value),
      ),
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return out;
});

final artistsProvider = Provider<List<TrackGroup>>((ref) {
  final tracks = ref.watch(tracksProvider).valueOrNull ?? const [];
  final map = <String, List<Track>>{};
  for (final t in tracks) {
    map.putIfAbsent(t.artist ?? 'Unknown artist', () => []).add(t);
  }
  return [for (final e in map.entries) TrackGroup(e.key, e.value)]
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
});

final foldersProvider = Provider<List<TrackGroup>>((ref) {
  final tracks = ref.watch(tracksProvider).valueOrNull ?? const [];
  final map = <String, List<Track>>{};
  for (final t in tracks) {
    map.putIfAbsent(p.dirname(t.path), () => []).add(t);
  }
  return [
    for (final e in map.entries)
      TrackGroup(e.key, e.value..sort((a, b) => a.path.compareTo(b.path))),
  ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
});

/// Disc → track number → title order.
List<Track> sortAlbumTracks(List<Track> tracks) => [...tracks]
  ..sort((a, b) {
    final d = (a.discNumber ?? 1).compareTo(b.discNumber ?? 1);
    if (d != 0) return d;
    final n = (a.trackNumber ?? 9999).compareTo(b.trackNumber ?? 9999);
    if (n != 0) return n;
    return (a.title ?? a.path).compareTo(b.title ?? b.path);
  });

String trackTitle(Track t) => t.title ?? p.basenameWithoutExtension(t.path);

// ---------------------------------------------------------------- scanning

class ScanState {
  const ScanState({this.running = false, this.last, this.error});
  final bool running;
  final ScanResult? last;
  final String? error;
}

class ScanController extends Notifier<ScanState> {
  @override
  ScanState build() => const ScanState();

  MusicScanner get _scanner => ref.read(musicScannerProvider);

  /// Scans the app folders plus any device folders. When [askPermission]
  /// is true (user tapped "Scan device"), requests audio access first and
  /// adds the standard Music / Download folders on first grant.
  Future<ScanResult?> scan({bool askPermission = false}) async {
    if (state.running) return null;
    state = ScanState(running: true, last: state.last);
    try {
      if (askPermission) {
        final granted = await requestAudioPermission();
        if (granted) await _addDeviceFolders();
      }
      final result = await _scanner.scan();
      state = ScanState(last: result);
      return result;
    } catch (e) {
      state = ScanState(last: state.last, error: '$e');
      return null;
    }
  }

  Future<void> _addDeviceFolders() async {
    final prefs = ref.read(prefsProvider);
    if (prefs.getBool(PrefsService.kDeviceFoldersAdded)) return;
    for (final dir in defaultDeviceMusicFolders()) {
      if (Directory(dir).existsSync()) await _scanner.addScanRoot(dir);
    }
    await prefs.setBool(PrefsService.kDeviceFoldersAdded, true);
  }
}

final scanControllerProvider = NotifierProvider<ScanController, ScanState>(
  ScanController.new,
);

/// Standard shared-storage folders on Android.
List<String> defaultDeviceMusicFolders() => Platform.isAndroid
    ? const [
        '/storage/emulated/0/Music',
        '/storage/emulated/0/Download',
        '/storage/emulated/0/Podcasts',
      ]
    : const [];
