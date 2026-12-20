/// File-manager operations: list, rename, move, copy, delete, new folder.
///
/// Rules (spec F): names are sanitized and keep their extension; nothing is
/// ever overwritten (a free "name (1).ext" is chosen instead); moves that
/// cannot be a rename (another volume) copy → verify size → delete source.
/// Every operation returns the `old path -> new path | null` map that the
/// caller hands to [FileSyncTarget]s (library DB, podcast DB, live queue).
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/constants.dart';
import '../../../core/utils/filename.dart';

enum FileSort { name, date, size, type }

class FileEntry {
  FileEntry(this.entity, this.stat);
  final FileSystemEntity entity;
  final FileStat stat;

  String get path => entity.path;
  String get name => p.basename(entity.path);
  bool get isDir => entity is Directory;
  bool get isAudio => !isDir && AppConstants.isAudioFile(entity.path);
  int get size => stat.size;
  DateTime get modified => stat.modified;
  String get ext => p.extension(entity.path).toLowerCase();
}

class FileOpException implements Exception {
  const FileOpException(this.message);
  final String message;
  @override
  String toString() => message;
}

class FileOps {
  const FileOps();

  /// Folders first, then files, in the requested order.
  Future<List<FileEntry>> list(
    String dirPath, {
    FileSort sort = FileSort.name,
    bool descending = false,
    bool audioOnly = true,
    bool showHidden = false,
  }) async {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return const [];
    final out = <FileEntry>[];
    await for (final e
        in dir.list(followLinks: false).handleError((Object _) {})) {
      final name = p.basename(e.path);
      if (!showHidden && name.startsWith('.')) continue;
      if (e is File && name.endsWith('.part')) continue; // in-flight download
      if (e is! Directory && e is! File) continue;
      if (audioOnly && e is File && !AppConstants.isAudioFile(e.path)) {
        continue;
      }
      try {
        out.add(FileEntry(e, e.statSync()));
      } catch (_) {
        /* vanished or unreadable */
      }
    }
    int cmp(FileEntry a, FileEntry b) {
      final r = switch (sort) {
        FileSort.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        FileSort.date => a.modified.compareTo(b.modified),
        FileSort.size => a.size.compareTo(b.size),
        FileSort.type =>
          a.ext.compareTo(b.ext) != 0
              ? a.ext.compareTo(b.ext)
              : a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      };
      return descending ? -r : r;
    }

    final dirs = out.where((e) => e.isDir).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final files = out.where((e) => !e.isDir).toList()..sort(cmp);
    return [...dirs, ...files];
  }

  /// Renames a file or folder in place. Files keep their extension.
  Future<Map<String, String?>> rename(String path, String newName) async {
    final isDir = FileSystemEntity.isDirectorySync(path);
    final (oldBase, ext) = isDir
        ? (p.basename(path), '')
        : splitNameExt(p.basename(path));
    var base = sanitizeFileName(newName.trim());
    // The user may type the extension again: don't double it.
    if (ext.isNotEmpty && base.toLowerCase().endsWith(ext.toLowerCase())) {
      base = base.substring(0, base.length - ext.length);
    }
    if (base.isEmpty || base == oldBase) return const {};
    final target = p.join(p.dirname(path), '$base$ext');
    if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
      throw FileOpException('"$base$ext" already exists here');
    }
    final changes = _describeTree(path, target);
    if (isDir) {
      await Directory(path).rename(target);
    } else {
      await File(path).rename(target);
    }
    return changes;
  }

  /// Moves [paths] into [destDir]. Returns old → new for every file moved.
  Future<Map<String, String?>> move(List<String> paths, String destDir) async {
    final changes = <String, String?>{};
    for (final src in paths) {
      if (p.equals(p.dirname(src), destDir)) continue;
      if (p.isWithin(src, destDir) || p.equals(src, destDir)) {
        throw const FileOpException('Can\'t move a folder into itself');
      }
      final target = _freeTarget(destDir, p.basename(src));
      final described = _describeTree(src, target);
      try {
        await _renameEntity(src, target);
      } on FileSystemException {
        // Different volume: copy, verify, then delete the original.
        await _copyEntity(src, target);
        if (!_sameSize(src, target)) {
          await _deleteEntity(target);
          throw FileOpException('Copy of "${p.basename(src)}" was incomplete');
        }
        await _deleteEntity(src);
      }
      changes.addAll(described);
    }
    return changes;
  }

  /// Copies [paths] into [destDir]; returns the new paths.
  Future<List<String>> copy(List<String> paths, String destDir) async {
    final created = <String>[];
    for (final src in paths) {
      if (FileSystemEntity.isDirectorySync(src) &&
          (p.isWithin(src, destDir) || p.equals(src, destDir))) {
        throw const FileOpException('Can\'t copy a folder into itself');
      }
      final target = _freeTarget(destDir, p.basename(src));
      await _copyEntity(src, target);
      created.add(target);
    }
    return created;
  }

  /// What deleting [paths] means for the library: every file (folders
  /// expanded) mapped to null. Call before the files move.
  Map<String, String?> describeDelete(List<String> paths) => {
    for (final path in paths) ..._describeTree(path, null),
  };

  /// Deletes files and folders (recursively). Returns old → null.
  Future<Map<String, String?>> delete(List<String> paths) async {
    final changes = <String, String?>{};
    for (final path in paths) {
      final described = _describeTree(path, null);
      await _deleteEntity(path);
      changes.addAll(described);
    }
    return changes;
  }

  Future<String> createFolder(String parent, String name) async {
    final clean = sanitizeFileName(name);
    final target = p.join(parent, clean);
    if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
      throw FileOpException('"$clean" already exists');
    }
    await Directory(target).create(recursive: true);
    return target;
  }

  // ---------------------------------------------------------------- helpers

  /// `file -> target` for a file, or every file under a folder mapped to
  /// its future location (null target = deleted).
  Map<String, String?> _describeTree(String src, String? target) {
    if (!FileSystemEntity.isDirectorySync(src)) return {src: target};
    final out = <String, String?>{};
    try {
      for (final f in Directory(
        src,
      ).listSync(recursive: true, followLinks: false).whereType<File>()) {
        out[f.path] = target == null
            ? null
            : p.join(target, p.relative(f.path, from: src));
      }
    } catch (_) {}
    return out;
  }

  String _freeTarget(String destDir, String name) {
    final first = p.join(destDir, name);
    if (FileSystemEntity.typeSync(first) == FileSystemEntityType.notFound) {
      return first;
    }
    final (base, ext) = FileSystemEntity.isDirectorySync(first)
        ? (name, '')
        : splitNameExt(name);
    for (var i = 1; ; i++) {
      final candidate = p.join(destDir, '$base ($i)$ext');
      if (FileSystemEntity.typeSync(candidate) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }

  Future<void> _renameEntity(String src, String target) async {
    if (FileSystemEntity.isDirectorySync(src)) {
      await Directory(src).rename(target);
    } else {
      await File(src).rename(target);
    }
  }

  Future<void> _copyEntity(String src, String target) async {
    if (FileSystemEntity.isDirectorySync(src)) {
      await Directory(target).create(recursive: true);
      await for (final e in Directory(src).list(followLinks: false)) {
        await _copyEntity(e.path, p.join(target, p.basename(e.path)));
      }
    } else {
      await File(src).copy(target);
    }
  }

  Future<void> _deleteEntity(String path) async {
    try {
      if (FileSystemEntity.isDirectorySync(path)) {
        await Directory(path).delete(recursive: true);
      } else {
        final f = File(path);
        if (f.existsSync()) await f.delete();
      }
    } on PathNotFoundException {
      // Already gone (e.g. the same file listed under two paths): the
      // goal — no file at [path] — is met.
    }
  }

  bool _sameSize(String a, String b) {
    int size(String path) {
      if (!FileSystemEntity.isDirectorySync(path))
        return File(path).lengthSync();
      var total = 0;
      for (final f in Directory(
        path,
      ).listSync(recursive: true, followLinks: false).whereType<File>()) {
        total += f.lengthSync();
      }
      return total;
    }

    try {
      return size(a) == size(b);
    } catch (_) {
      return false;
    }
  }
}
