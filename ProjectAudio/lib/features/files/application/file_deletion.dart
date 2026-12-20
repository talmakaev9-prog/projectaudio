/// Undo-able delete. Files are first moved into a hidden `.pa-trash`
/// folder beside them (same volume, so it is a cheap rename), and deleted
/// for good only when the undo window closes. The library, podcasts and
/// the play queue are updated at that point, so Undo needs no repair.
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'file_sync.dart';

/// Moves files in and out of `.pa-trash/<stamp>/` next to them.
class Trash {
  const Trash();

  static const dirName = '.pa-trash';

  /// Moves [paths] aside. On failure, whatever was already moved is put
  /// back and the error is rethrown.
  Future<TrashBatch> stash(List<String> paths) async {
    final stamp = '${DateTime.now().millisecondsSinceEpoch}';
    final moved = <(String, String)>[];
    final bins = <String>{};
    try {
      for (final path in paths) {
        final type = FileSystemEntity.typeSync(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        final bin = Directory(p.join(p.dirname(path), dirName, stamp));
        await bin.create(recursive: true);
        bins.add(bin.path);
        final target = p.join(bin.path, p.basename(path));
        if (type == FileSystemEntityType.directory) {
          await Directory(path).rename(target);
        } else {
          await File(path).rename(target);
        }
        moved.add((path, target));
      }
    } catch (_) {
      await restore(TrashBatch(moved, bins.toList()));
      rethrow;
    }
    return TrashBatch(moved, bins.toList());
  }

  /// Puts everything back where it was (Undo).
  Future<void> restore(TrashBatch batch) async {
    for (final (original, trashed) in batch.items.reversed) {
      if (FileSystemEntity.typeSync(original, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue; // something new took the name meanwhile: leave it in trash
      }
      try {
        if (FileSystemEntity.isDirectorySync(trashed)) {
          await Directory(trashed).rename(original);
        } else if (File(trashed).existsSync()) {
          await File(trashed).rename(original);
        }
      } on FileSystemException {
        /* keep going with the rest */
      }
    }
    await _removeEmptyBins(batch.bins);
  }

  /// Deletes the stashed files for good.
  Future<void> purge(TrashBatch batch) async {
    for (final bin in batch.bins) {
      try {
        await Directory(bin).delete(recursive: true);
      } on FileSystemException {
        /* already gone */
      }
    }
    await _removeEmptyBins(batch.bins);
  }

  /// Leftovers from an undo window the app did not survive (killed while
  /// "Deleted · Undo" was showing).
  Future<void> purgeStale(
    String dir, {
    Duration olderThan = const Duration(minutes: 5),
  }) async {
    final root = Directory(p.join(dir, dirName));
    if (!root.existsSync()) return;
    final cutoff = DateTime.now().subtract(olderThan).millisecondsSinceEpoch;
    try {
      await for (final e in root.list(followLinks: false)) {
        final stamp = int.tryParse(p.basename(e.path));
        if (stamp != null && stamp < cutoff) {
          await e.delete(recursive: true);
        }
      }
      if (root.listSync().isEmpty) await root.delete();
    } on FileSystemException {
      /* best effort */
    }
  }

  Future<void> _removeEmptyBins(List<String> bins) async {
    for (final bin in bins) {
      for (final dir in [bin, p.dirname(bin)]) {
        try {
          final d = Directory(dir);
          if (d.existsSync() && d.listSync().isEmpty) await d.delete();
        } on FileSystemException {
          /* not empty or not ours */
        }
      }
    }
  }
}

class TrashBatch {
  const TrashBatch(this.items, this.bins);

  /// (original path, path inside the trash folder).
  final List<(String, String)> items;
  final List<String> bins;
}

/// Paths deleted but still undo-able; lists hide them meanwhile.
final pendingDeletionsProvider = StateProvider<Set<String>>((ref) => const {});

/// A delete waiting for its undo window: [undo] or [commit], once.
class PendingDelete {
  PendingDelete._(this._ref, this._batch, this._changes);
  final Ref _ref;
  final TrashBatch _batch;
  final Map<String, String?> _changes;
  bool _done = false;

  /// Files and folders that were moved aside.
  int get itemCount => _batch.items.length;

  Set<String> get _hidden => {
    ..._changes.keys,
    for (final (original, _) in _batch.items) original,
  };

  Future<void> undo() async {
    if (_done) return;
    _done = true;
    await const Trash().restore(_batch);
    _unhide();
  }

  Future<void> commit() async {
    if (_done) return;
    _done = true;
    await const Trash().purge(_batch);
    await _ref.read(fileSyncProvider).apply(_changes, rescan: false);
    _unhide();
  }

  void _unhide() {
    final pending = _ref.read(pendingDeletionsProvider.notifier);
    pending.state = pending.state.difference(_hidden);
  }
}

class FileDeletion {
  FileDeletion(this._ref);
  final Ref _ref;

  /// Moves [paths] aside and hides them from lists. Throws
  /// [FileSystemException] when the OS refuses (e.g. SD card without
  /// "All files access"); nothing is changed then.
  Future<PendingDelete> stage(List<String> paths) async {
    final changes = _ref.read(fileOpsProvider).describeDelete(paths);
    final batch = await const Trash().stash(paths);
    final pending = PendingDelete._(_ref, batch, changes);
    final hidden = _ref.read(pendingDeletionsProvider.notifier);
    hidden.state = {...hidden.state, ...pending._hidden};
    return pending;
  }
}

final fileDeletionProvider = Provider<FileDeletion>(FileDeletion.new);
