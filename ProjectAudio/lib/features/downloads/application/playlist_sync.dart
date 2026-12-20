/// Saved playlists that are kept in sync: each check lists the playlist and
/// downloads only the videos that are not in its folder yet (the queue
/// skips files whose name already carries the video id).
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/prefs_service.dart';
import '../../../main.dart' show prefsProvider;
import '../domain/media_downloader.dart';
import 'download_queue.dart';

class SyncedPlaylist {
  const SyncedPlaylist({
    required this.id,
    required this.url,
    required this.title,
    this.format = AudioFormatChoice.best,
    this.auto = true,
    this.lastSyncMs,
  });

  final String id;
  final String url;
  final String title;
  final AudioFormatChoice format;

  /// Checked automatically (on app start and every few hours while open).
  final bool auto;
  final int? lastSyncMs;

  DateTime? get lastSync => lastSyncMs == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(lastSyncMs!);

  SyncedPlaylist copyWith({bool? auto, int? lastSyncMs, String? title}) =>
      SyncedPlaylist(
        id: id,
        url: url,
        title: title ?? this.title,
        format: format,
        auto: auto ?? this.auto,
        lastSyncMs: lastSyncMs ?? this.lastSyncMs,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'url': url,
    'title': title,
    'format': format.name,
    'auto': auto,
    'lastSyncMs': lastSyncMs,
  };

  static SyncedPlaylist? fromJson(Object? j) {
    if (j is! Map) return null;
    final url = j['url'];
    if (url is! String || url.isEmpty) return null;
    return SyncedPlaylist(
      id: '${j['id'] ?? url}',
      url: url,
      title: '${j['title'] ?? url}',
      format: AudioFormatChoice.fromName('${j['format']}'),
      auto: j['auto'] != false,
      lastSyncMs: j['lastSyncMs'] is int ? j['lastSyncMs'] as int : null,
    );
  }
}

/// Parses / encodes the saved list (pure; unit-tested).
List<SyncedPlaylist> decodeSyncedPlaylists(String? raw) {
  if (raw == null || raw.isEmpty) return const [];
  try {
    final list = jsonDecode(raw);
    if (list is! List) return const [];
    return [for (final e in list) ?SyncedPlaylist.fromJson(e)];
  } catch (_) {
    return const [];
  }
}

String encodeSyncedPlaylists(List<SyncedPlaylist> list) =>
    jsonEncode([for (final p in list) p.toJson()]);

/// Which playlists are due for an automatic check at [now].
List<SyncedPlaylist> duePlaylists(
  List<SyncedPlaylist> list,
  DateTime now,
  Duration interval,
) => [
  for (final p in list)
    if (p.auto &&
        (p.lastSyncMs == null ||
            now.millisecondsSinceEpoch - p.lastSyncMs! >=
                interval.inMilliseconds))
      p,
];

class PlaylistSyncNotifier extends Notifier<List<SyncedPlaylist>> {
  Timer? _timer;

  @override
  List<SyncedPlaylist> build() {
    ref.onDispose(() => _timer?.cancel());
    try {
      return decodeSyncedPlaylists(
        ref.read(prefsProvider).getString(PrefsService.kSyncedPlaylists),
      );
    } catch (_) {
      return const [];
    }
  }

  Future<void> _save() async {
    try {
      await ref
          .read(prefsProvider)
          .setString(
            PrefsService.kSyncedPlaylists,
            encodeSyncedPlaylists(state),
          );
    } catch (_) {}
  }

  Duration get interval {
    try {
      final h =
          int.tryParse(
            ref
                    .read(prefsProvider)
                    .getString(PrefsService.kPlaylistSyncHours) ??
                '',
          ) ??
          24;
      return Duration(hours: h.clamp(1, 24 * 7));
    } catch (_) {
      return const Duration(hours: 24);
    }
  }

  bool contains(String url) => state.any((p) => p.url == url.trim());

  /// Saves a playlist for syncing; returns its id (existing id if saved).
  Future<String> add({
    required String url,
    required String title,
    AudioFormatChoice format = AudioFormatChoice.best,
  }) async {
    for (final p in state) {
      if (p.url == url.trim()) return p.id;
    }
    final id = 'pl-${DateTime.now().microsecondsSinceEpoch}';
    state = [
      ...state,
      SyncedPlaylist(
        id: id,
        url: url.trim(),
        title: title,
        format: format,
        // The job that saved it is downloading now.
        lastSyncMs: DateTime.now().millisecondsSinceEpoch,
      ),
    ];
    await _save();
    return id;
  }

  Future<void> remove(String id) async {
    state = [
      for (final p in state)
        if (p.id != id) p,
    ];
    await _save();
  }

  Future<void> setAuto(String id, bool auto) async {
    state = [for (final p in state) p.id == id ? p.copyWith(auto: auto) : p];
    await _save();
  }

  /// Queues a check of [p] (downloads only new videos). Skipped if a sync
  /// of the same playlist is already queued or running.
  Future<void> syncNow(SyncedPlaylist p) async {
    final queue = ref.read(downloadQueueProvider);
    final busy = queue.any(
      (j) =>
          j.syncId == p.id &&
          (j.status == JobStatus.queued || j.status == JobStatus.running),
    );
    if (!busy) {
      ref
          .read(downloadQueueProvider.notifier)
          .enqueue(
            url: p.url,
            title: p.title,
            format: p.format,
            wholePlaylist: true,
            syncId: p.id,
          );
    }
    state = [
      for (final x in state)
        x.id == p.id
            ? x.copyWith(lastSyncMs: DateTime.now().millisecondsSinceEpoch)
            : x,
    ];
    await _save();
  }

  Future<void> syncAll() async {
    for (final p in [...state]) {
      await syncNow(p);
    }
  }

  /// Checks due playlists now and then every hour while the app runs.
  void startAutoSync() {
    if (!ref.read(mediaDownloaderProvider).isSupported) return;
    _timer?.cancel();
    unawaited(_checkDue());
    _timer = Timer.periodic(const Duration(hours: 1), (_) => _checkDue());
  }

  Future<void> _checkDue() async {
    for (final p in duePlaylists(state, DateTime.now(), interval)) {
      await syncNow(p);
    }
  }
}

final playlistSyncProvider =
    NotifierProvider<PlaylistSyncNotifier, List<SyncedPlaylist>>(
      PlaylistSyncNotifier.new,
    );
