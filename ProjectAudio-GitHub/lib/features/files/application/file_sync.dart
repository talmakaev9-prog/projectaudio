/// Mirrors file-manager changes into the library DB, podcast downloads and
/// the live play queue, then re-indexes. A provider (not a widget helper)
/// so work that finishes after a screen closed — an undo window running
/// out — can still sync.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../main.dart'
    show
        audioHandlerProvider,
        podcastRepositoryProvider,
        trackRepositoryProvider;
import '../../music/application/music_providers.dart';
import 'file_ops.dart';

final fileOpsProvider = Provider<FileOps>((ref) => const FileOps());

class FileSync {
  FileSync(this._ref);
  final Ref _ref;

  /// [changes] maps `old path -> new path`, or `-> null` for deleted files.
  Future<void> apply(Map<String, String?> changes, {bool rescan = true}) async {
    if (changes.isNotEmpty) {
      await _ref.read(trackRepositoryProvider).syncPaths(changes);
      await _ref.read(podcastRepositoryProvider).syncEpisodeFiles(changes);
      await _ref.read(audioHandlerProvider).syncPaths(changes);
    }
    if (rescan) unawaited(_ref.read(scanControllerProvider.notifier).scan());
  }
}

final fileSyncProvider = Provider<FileSync>(FileSync.new);
