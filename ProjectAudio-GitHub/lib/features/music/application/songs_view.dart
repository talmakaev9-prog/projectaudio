/// What the Songs list shows: search text, sort order and a quick filter.
/// [applySongsView] is pure so it is unit-tested; the providers wire it to
/// the library stream and hide songs whose delete is still undo-able.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/constants.dart';
import '../../../data/db/app_database.dart';
import '../../files/application/file_deletion.dart';
import 'music_providers.dart';

enum SongSort {
  title('Title'),
  artist('Artist'),
  album('Album'),
  added('Date added'),
  duration('Length'),
  plays('Most played');

  const SongSort(this.label);
  final String label;

  /// Newest / longest / most played first feels natural for these.
  bool get descendingByDefault =>
      this == SongSort.added ||
      this == SongSort.duration ||
      this == SongSort.plays;
}

enum SongFilter {
  all('All'),
  youtube('YouTube'),
  soundcloud('SoundCloud'),
  recent('Added this month'),
  unplayed('Never played');

  const SongFilter(this.label);
  final String label;
}

class SongsView {
  const SongsView({
    this.query = '',
    this.sort = SongSort.title,
    this.descending = false,
    this.filter = SongFilter.all,
  });

  final String query;
  final SongSort sort;
  final bool descending;
  final SongFilter filter;

  bool get isDefault =>
      query.isEmpty &&
      sort == SongSort.title &&
      !descending &&
      filter == SongFilter.all;

  SongsView copyWith({
    String? query,
    SongSort? sort,
    bool? descending,
    SongFilter? filter,
  }) => SongsView(
    query: query ?? this.query,
    sort: sort ?? this.sort,
    descending: descending ?? this.descending,
    filter: filter ?? this.filter,
  );

  /// Picking the active sort again flips the direction; a new sort starts
  /// in its natural direction.
  SongsView withSort(SongSort s) => s == sort
      ? copyWith(descending: !descending)
      : copyWith(sort: s, descending: s.descendingByDefault);
}

bool _inFolder(Track t, String folderName) =>
    p.split(p.dirname(t.path)).contains(folderName);

List<Track> applySongsView(
  Iterable<Track> tracks,
  SongsView view, {
  required DateTime now,
}) {
  final q = view.query.trim().toLowerCase();
  final monthAgo = now
      .subtract(const Duration(days: 30))
      .millisecondsSinceEpoch;

  bool keep(Track t) {
    final passes = switch (view.filter) {
      SongFilter.all => true,
      SongFilter.youtube => _inFolder(t, AppConstants.youtubeDirName),
      SongFilter.soundcloud => _inFolder(t, AppConstants.soundcloudDirName),
      SongFilter.recent => t.addedMs >= monthAgo,
      SongFilter.unplayed => t.playCount == 0,
    };
    if (!passes) return false;
    if (q.isEmpty) return true;
    return trackTitle(t).toLowerCase().contains(q) ||
        (t.artist ?? '').toLowerCase().contains(q) ||
        (t.album ?? '').toLowerCase().contains(q) ||
        p.basename(t.path).toLowerCase().contains(q);
  }

  String text(String? s) => (s ?? '').toLowerCase();
  int byTitle(Track a, Track b) =>
      trackTitle(a).toLowerCase().compareTo(trackTitle(b).toLowerCase());

  int compare(Track a, Track b) {
    final r = switch (view.sort) {
      SongSort.title => byTitle(a, b),
      SongSort.artist => text(a.artist).compareTo(text(b.artist)),
      SongSort.album =>
        text(a.album).compareTo(text(b.album)) != 0
            ? text(a.album).compareTo(text(b.album))
            : (a.trackNumber ?? 9999).compareTo(b.trackNumber ?? 9999),
      SongSort.added => a.addedMs.compareTo(b.addedMs),
      SongSort.duration => (a.durationMs ?? 0).compareTo(b.durationMs ?? 0),
      SongSort.plays => a.playCount.compareTo(b.playCount),
    };
    final directed = view.descending ? -r : r;
    // Ties (same artist, same play count…) read best in title order.
    return directed != 0 ? directed : byTitle(a, b);
  }

  return tracks.where(keep).toList()..sort(compare);
}

final songsViewProvider = StateProvider<SongsView>((ref) => const SongsView());

/// The Songs list as shown: filtered, sorted, minus undo-able deletes.
final visibleSongsProvider = Provider<AsyncValue<List<Track>>>((ref) {
  final view = ref.watch(songsViewProvider);
  final pending = ref.watch(pendingDeletionsProvider);
  return ref
      .watch(tracksProvider)
      .whenData(
        (list) => applySongsView(
          pending.isEmpty ? list : list.where((t) => !pending.contains(t.path)),
          view,
          now: DateTime.now(),
        ),
      );
});
