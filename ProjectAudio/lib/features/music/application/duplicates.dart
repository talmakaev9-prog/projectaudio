/// Duplicate detection for the library.
///
/// Three ways to match (any combination):
///  - [DuplicateMode.exactFile]: identical bytes (size, then SHA-1).
///  - [DuplicateMode.youtubeId]: the same YouTube video downloaded twice
///    (file names carry `[videoId]`).
///  - [DuplicateMode.metadata]: same title + artist (cleaned of "(Official
///    Video)", track numbers, …) and a length within 3 seconds — catches
///    the same song in different formats or from different sources.
/// Overlapping matches are merged into one group. In each group the best
/// copy (largest file, then oldest) is kept; the rest are pre-selected.
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../../data/db/app_database.dart';

enum DuplicateMode {
  exactFile('Identical files'),
  youtubeId('Same YouTube video'),
  metadata('Same title, artist & length');

  const DuplicateMode(this.label);
  final String label;
}

class DuplicateGroup {
  DuplicateGroup(this.tracks, this.reasons, this.keep);

  /// Best copy first.
  final List<Track> tracks;
  final Set<DuplicateMode> reasons;

  /// Suggested copy to keep.
  final Track keep;
}

final _videoId = RegExp(r'\[([A-Za-z0-9_-]{11})\]');

String? youtubeIdOf(String path) =>
    _videoId.firstMatch(p.basename(path))?.group(1);

/// Lower-case title without decorations, for metadata matching.
String normalizeTitle(String s) {
  var t = s.toLowerCase();
  t = t.replaceAll(RegExp(r'\[[^\]]*\]'), ' '); // [id], [Official Video]
  t = t.replaceAll(
    RegExp(
      r'\((official|lyrics?|audio|video|visuali[sz]er|hd|hq|4k|mv|'
      r'remaster(ed)?( \d{4})?|explicit|clean)[^)]*\)',
    ),
    ' ',
  );
  t = t.replaceAll(RegExp(r'official (music )?(video|audio)|lyric video'), ' ');
  t = t.replaceFirst(RegExp(r'^\s*\d{1,4}\s*[-.)]\s*'), ''); // "004 - "
  t = t.replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ');
  return t.trim().replaceAll(RegExp(r'\s+'), ' ');
}

String _titleOf(Track t) => t.title ?? p.basenameWithoutExtension(t.path);

/// Groups [tracks] by the chosen [modes]. [hash] computes a file hash
/// (overridable in tests); [onProgress] gets 0..1 while hashing.
Future<List<DuplicateGroup>> findDuplicates(
  List<Track> tracks,
  Set<DuplicateMode> modes, {
  Future<String?> Function(String path)? hash,
  void Function(double)? onProgress,
}) async {
  final parent = <int, int>{for (final t in tracks) t.id: t.id};
  final why = <int, Set<DuplicateMode>>{};
  int find(int x) {
    while (parent[x] != x) {
      parent[x] = parent[parent[x]!]!;
      x = parent[x]!;
    }
    return x;
  }

  void union(List<Track> group, DuplicateMode mode) {
    if (group.length < 2) return;
    final root = find(group.first.id);
    for (final t in group) {
      parent[find(t.id)] = root;
      why.putIfAbsent(t.id, () => {}).add(mode);
    }
  }

  if (modes.contains(DuplicateMode.youtubeId)) {
    final byId = <String, List<Track>>{};
    for (final t in tracks) {
      final id = youtubeIdOf(t.path);
      if (id != null) byId.putIfAbsent(id, () => []).add(t);
    }
    for (final g in byId.values) {
      union(g, DuplicateMode.youtubeId);
    }
  }

  if (modes.contains(DuplicateMode.metadata)) {
    final byKey = <String, List<Track>>{};
    for (final t in tracks) {
      final title = normalizeTitle(_titleOf(t));
      if (title.isEmpty) continue;
      final artist = normalizeTitle(t.artist ?? '');
      byKey.putIfAbsent('$title|$artist', () => []).add(t);
    }
    for (final g in byKey.values) {
      if (g.length < 2) continue;
      // Same name but a different length = a different version (live, edit).
      final sorted = [...g]
        ..sort((a, b) => (a.durationMs ?? 0).compareTo(b.durationMs ?? 0));
      var cluster = <Track>[sorted.first];
      for (final t in sorted.skip(1)) {
        final prev = cluster.last.durationMs, cur = t.durationMs;
        final close = prev == null || cur == null || (cur - prev).abs() <= 3000;
        if (close) {
          cluster.add(t);
        } else {
          union(cluster, DuplicateMode.metadata);
          cluster = [t];
        }
      }
      union(cluster, DuplicateMode.metadata);
    }
  }

  if (modes.contains(DuplicateMode.exactFile)) {
    final hasher = hash ?? _sha1;
    final bySize = <int, List<Track>>{};
    for (final t in tracks) {
      final size = t.sizeBytes ?? _size(t.path);
      if (size != null && size > 0) bySize.putIfAbsent(size, () => []).add(t);
    }
    final candidates = [
      for (final g in bySize.values)
        if (g.length > 1) g,
    ];
    final total = candidates.fold<int>(0, (n, g) => n + g.length);
    var done = 0;
    for (final g in candidates) {
      final byHash = <String, List<Track>>{};
      for (final t in g) {
        final h = await hasher(t.path);
        done++;
        onProgress?.call(total == 0 ? 1 : done / total);
        if (h != null) byHash.putIfAbsent(h, () => []).add(t);
      }
      for (final same in byHash.values) {
        union(same, DuplicateMode.exactFile);
      }
    }
  }

  final clusters = <int, List<Track>>{};
  for (final t in tracks) {
    if (!why.containsKey(t.id)) continue;
    clusters.putIfAbsent(find(t.id), () => []).add(t);
  }
  final groups = <DuplicateGroup>[];
  for (final c in clusters.values) {
    if (c.length < 2) continue;
    final ranked = [...c]..sort(_better);
    groups.add(
      DuplicateGroup(ranked, {for (final t in c) ...?why[t.id]}, ranked.first),
    );
  }
  groups.sort(
    (a, b) =>
        _titleOf(a.keep)
            .toLowerCase()
            .compareTo(_titleOf(b.keep).toLowerCase()),
  );
  return groups;
}

/// Best copy first: not a " (1)" copy, larger file, played more, older.
int _better(Track a, Track b) {
  bool copyName(Track t) =>
      RegExp(r' \(\d+\)$').hasMatch(p.basenameWithoutExtension(t.path));
  final c = (copyName(a) ? 1 : 0).compareTo(copyName(b) ? 1 : 0);
  if (c != 0) return c;
  final s = (b.sizeBytes ?? 0).compareTo(a.sizeBytes ?? 0);
  if (s != 0) return s;
  final pl = b.playCount.compareTo(a.playCount);
  if (pl != 0) return pl;
  return a.addedMs.compareTo(b.addedMs);
}

int? _size(String path) {
  try {
    return File(path).lengthSync();
  } catch (_) {
    return null;
  }
}

Future<String?> _sha1(String path) async {
  try {
    final digest = await sha1.bind(File(path).openRead()).first;
    return digest.toString();
  } catch (_) {
    return null;
  }
}
