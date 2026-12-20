/// The Songs tab: search, sort, quick filters, Play / Shuffle, and
/// multi-select (long-press, Ctrl/⌘-click; Esc clears, Ctrl/⌘+A selects
/// all). The selection's actions live in the Music tab's app bar.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/common.dart';
import '../../../core/ui/selection.dart';
import '../../../data/db/app_database.dart';
import '../application/music_providers.dart';
import '../application/songs_view.dart';
import 'track_widgets.dart';

class SongsList extends ConsumerStatefulWidget {
  const SongsList({super.key, required this.selection, required this.onScan});

  /// Selected track ids (shared with the Music tab's app bar).
  final SelectionController<int> selection;
  final VoidCallback onScan;

  @override
  ConsumerState<SongsList> createState() => _SongsListState();
}

class _SongsListState extends ConsumerState<SongsList> {
  late final TextEditingController _search = TextEditingController(
    text: ref.read(songsViewProvider).query,
  );

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _setView(SongsView v) => ref.read(songsViewProvider.notifier).state = v;

  void _reset() {
    _search.clear();
    _setView(const SongsView());
  }

  @override
  Widget build(BuildContext context) {
    // Selected songs that a filter or a delete hid are deselected.
    ref.listen<AsyncValue<List<Track>>>(visibleSongsProvider, (_, next) {
      final list = next.valueOrNull;
      if (list != null) widget.selection.retain(list.map((t) => t.id));
    });

    final view = ref.watch(songsViewProvider);
    final library = ref.watch(tracksProvider);
    final songs = ref.watch(visibleSongsProvider);

    if (library.valueOrNull?.isEmpty ?? false) {
      return EmptyState(
        icon: Icons.library_music_outlined,
        title: 'No music yet',
        message:
            'Scan your phone for songs in Music and Download, or grab '
            'audio from YouTube and SoundCloud with the download button above.',
        actionLabel: 'Scan device',
        onAction: widget.onScan,
      );
    }

    return Column(
      children: [
        _Toolbar(
          controller: _search,
          view: view,
          onQuery: (q) => _setView(view.copyWith(query: q)),
          onSort: (s) => _setView(view.withSort(s)),
          onFilter: (f) => _setView(view.copyWith(filter: f)),
        ),
        Expanded(
          child: songs.when(
            loading: () => centeredSpinner,
            error: (e, _) => ErrorState(message: '$e'),
            data: (list) => _list(list, view),
          ),
        ),
      ],
    );
  }

  Widget _list(List<Track> list, SongsView view) {
    final selection = widget.selection;
    if (list.isEmpty) {
      return EmptyState(
        icon: Icons.search_off,
        title: 'No songs match',
        message: view.query.isEmpty
            ? 'Nothing in "${view.filter.label}" yet.'
            : 'Nothing matches "${view.query}"'
                  '${view.filter == SongFilter.all ? '' : ' in ${view.filter.label}'}.',
        actionLabel: 'Show all songs',
        onAction: _reset,
      );
    }
    return SelectionShortcuts<int>(
      controller: selection,
      allKeys: () => list.map((t) => t.id),
      child: ListenableBuilder(
        listenable: selection,
        builder: (context, _) {
          final selecting = selection.active;
          return RefreshIndicator(
            onRefresh: () => ref.read(scanControllerProvider.notifier).scan(),
            child: ListView.builder(
              itemCount: list.length + 1,
              itemBuilder: (context, i) {
                if (i == 0) {
                  return _Summary(
                    filtered: !view.isDefault,
                    onReset: _reset,
                    tracks: list,
                  );
                }
                final t = list[i - 1];
                return TrackTile(
                  key: ValueKey(t.id),
                  track: t,
                  selectionMode: selecting,
                  selected: selection.contains(t.id),
                  onLongPress: () => selection.toggle(t.id),
                  onTap: () {
                    if (selecting || selectModifierPressed) {
                      selection.toggle(t.id);
                    } else {
                      playTracks(ref, list, i - 1);
                    }
                  },
                );
              },
            ),
          );
        },
      ),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.controller,
    required this.view,
    required this.onQuery,
    required this.onSort,
    required this.onFilter,
  });

  final TextEditingController controller;
  final SongsView view;
  final ValueChanged<String> onQuery;
  final ValueChanged<SongSort> onSort;
  final ValueChanged<SongFilter> onFilter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 4),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  onChanged: onQuery,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    hintText: 'Search songs, artists, albums',
                    prefixIcon: const Icon(Icons.search),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(28),
                      borderSide: BorderSide.none,
                    ),
                    suffixIcon: view.query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              controller.clear();
                              onQuery('');
                            },
                          ),
                  ),
                ),
              ),
              PopupMenuButton<SongSort>(
                tooltip:
                    'Sort: ${view.sort.label}, '
                    '${view.descending ? 'descending' : 'ascending'}',
                onSelected: onSort,
                itemBuilder: (_) => [
                  for (final s in SongSort.values)
                    CheckedPopupMenuItem(
                      value: s,
                      checked: s == view.sort,
                      child: Text(
                        s == view.sort
                            ? '${s.label} ${view.descending ? '↓' : '↑'}'
                            : s.label,
                      ),
                    ),
                ],
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.sort),
                      const SizedBox(width: 2),
                      Icon(
                        view.descending
                            ? Icons.arrow_downward
                            : Icons.arrow_upward,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 44,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              for (final f in SongFilter.values)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(f.label),
                    selected: view.filter == f,
                    onSelected: (_) => onFilter(f),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Song count with "Reset view" when filtered, then Play / Shuffle.
class _Summary extends StatelessWidget {
  const _Summary({
    required this.filtered,
    required this.onReset,
    required this.tracks,
  });

  final bool filtered;
  final VoidCallback onReset;
  final List<Track> tracks;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        // Fixed height: the Reset button appearing doesn't move the list.
        SizedBox(
          height: 40,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
            child: Row(
              children: [
                Text(
                  songCount(tracks.length),
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                if (filtered)
                  TextButton(
                    onPressed: onReset,
                    child: const Text('Reset view'),
                  ),
              ],
            ),
          ),
        ),
        PlayShuffleBar(tracks: tracks),
      ],
    );
  }
}
