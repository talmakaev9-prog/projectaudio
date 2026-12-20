/// Local Music: Songs, Albums, Artists, Folders and Playlists, with search,
/// multi-select on Songs, device scanning and the YouTube / SoundCloud
/// downloader one tap away.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/share/share_content.dart';
import '../../../core/ui/action_menu.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/selection.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart' show trackRepositoryProvider;
import '../../downloads/presentation/downloads_tab.dart';
import '../application/music_providers.dart';
import '../application/songs_view.dart';
import 'duplicates_screen.dart';
import 'music_detail_screens.dart';
import 'songs_list.dart';
import 'track_widgets.dart';
import '../../../core/ui/motion.dart';

class MusicTab extends ConsumerStatefulWidget {
  const MusicTab({super.key});

  @override
  ConsumerState<MusicTab> createState() => _MusicTabState();
}

class _MusicTabState extends ConsumerState<MusicTab>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(
    length: 5,
    vsync: this,
    animationDuration: MotionScope.read(context).of(kTabScrollDuration),
  );

  /// Selected song ids in the Songs list.
  final _selection = SelectionController<int>();

  @override
  void initState() {
    super.initState();
    // Leaving Songs ends multi-select (the bar's actions are about songs).
    _tabs.addListener(() {
      if (_tabs.index != 0) _selection.clear();
    });
    // Index the app's own folders (downloads, podcasts...) on every start;
    // incremental, so it is cheap. Device folders need the user's OK first.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(scanControllerProvider.notifier).scan();
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    _selection.dispose();
    super.dispose();
  }

  Future<void> _scanDevice() async {
    final result = await ref
        .read(scanControllerProvider.notifier)
        .scan(askPermission: true);
    if (!mounted) return;
    final err = ref.read(scanControllerProvider).error;
    if (err != null) {
      showSnack(context, 'Scan failed: $err');
    } else if (result != null) {
      showSnack(
        context,
        'Found ${result.scanned} songs'
        '${result.insertedOrUpdated > 0 ? ' · ${result.insertedOrUpdated} new or updated' : ''}',
      );
    }
  }

  /// Selected songs in on-screen order.
  List<Track> _selectedTracks() {
    final list = ref.read(visibleSongsProvider).valueOrNull ?? const <Track>[];
    return [
      for (final t in list)
        if (_selection.contains(t.id)) t,
    ];
  }

  Future<void> _withSelection(
    Future<void> Function(List<Track> tracks) action, {
    bool clear = true,
  }) async {
    final tracks = _selectedTracks();
    if (tracks.isEmpty) return;
    await action(tracks);
    if (clear && mounted) _selection.clear();
  }

  List<ItemAction> _selectionMenu() => [
    ItemAction(Icons.playlist_play, 'Play next', () {
      _withSelection((t) async {
        await playTracksNext(ref, t);
        if (mounted) showSnack(context, 'Playing ${songCount(t.length)} next');
      });
    }),
    ItemAction(Icons.playlist_add, 'Add to playlist', () {
      _withSelection((t) => showAddToPlaylist(context, ref, t));
    }),
    ItemAction(Icons.share_outlined, 'Share', () {
      _withSelection(
        (t) => shareWithFeedback(context, shareTracks(t)),
        clear: false,
      );
    }),
    ItemAction(Icons.delete_outline, 'Delete from device', () {
      _withSelection((t) => deleteTracks(context, ref, t), clear: false);
    }, destructive: true),
  ];

  PreferredSizeWidget _tabBar(ScanState scan) => PreferredSize(
    preferredSize: const Size.fromHeight(50),
    child: Column(
      children: [
        TabBar(
          controller: _tabs,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: const [
            Tab(text: 'Songs'),
            Tab(text: 'Albums'),
            Tab(text: 'Artists'),
            Tab(text: 'Folders'),
            Tab(text: 'Playlists'),
          ],
        ),
        SizedBox(
          height: 2,
          child: scan.running ? const LinearProgressIndicator() : null,
        ),
      ],
    ),
  );

  PreferredSizeWidget _selectionBar(ScanState scan) {
    final visible =
        ref.read(visibleSongsProvider).valueOrNull ?? const <Track>[];
    final ids = visible.map((t) => t.id);
    final all = _selection.containsAll(ids);
    return selectionAppBar(
      context: context,
      count: _selection.count,
      allSelected: all,
      onClear: _selection.clear,
      onToggleAll: () => all ? _selection.clear() : _selection.selectAll(ids),
      bottom: _tabBar(scan),
      actions: [
        IconButton(
          tooltip: 'Play selected',
          icon: const Icon(Icons.play_arrow),
          onPressed: () => _withSelection((t) => playTracks(ref, t, 0)),
        ),
        IconButton(
          tooltip: 'Add to queue',
          icon: const Icon(Icons.queue_music),
          onPressed: () => _withSelection((t) async {
            await enqueueTracks(ref, t);
            if (mounted) {
              showSnack(context, 'Added ${songCount(t.length)} to the queue');
            }
          }),
        ),
        Builder(
          builder: (buttonContext) => IconButton(
            tooltip: 'More actions',
            icon: const Icon(Icons.more_vert),
            onPressed: () => showActionMenu(buttonContext, _selectionMenu()),
          ),
        ),
      ],
    );
  }

  PreferredSizeWidget _normalBar(ScanState scan) => AppBar(
    title: const Text('Music'),
    actions: [
      IconButton(
        tooltip: 'Search library',
        icon: const Icon(Icons.search),
        onPressed: () =>
            showSearch(context: context, delegate: TrackSearchDelegate(ref)),
      ),
      IconButton(
        tooltip: 'Download from YouTube / SoundCloud',
        icon: const Icon(Icons.download_outlined),
        onPressed: () =>
            Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const DownloadsTab())),
      ),
      PopupMenuButton<String>(
        tooltip: 'More',
        onSelected: (v) {
          if (v == 'scan') _scanDevice();
          if (v == 'duplicates') {
            Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const DuplicatesScreen()));
          }
          if (v == 'folders') {
            Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const ScanFoldersScreen()),
            );
          }
        },
        itemBuilder: (_) => const [
          PopupMenuItem(
            value: 'scan',
            child: ListTile(
              leading: Icon(Icons.refresh),
              title: Text('Scan for music'),
            ),
          ),
          PopupMenuItem(
            value: 'duplicates',
            child: ListTile(
              leading: Icon(Icons.content_copy),
              title: Text('Find duplicates'),
            ),
          ),
          PopupMenuItem(
            value: 'folders',
            child: ListTile(
              leading: Icon(Icons.folder_outlined),
              title: Text('Music folders'),
            ),
          ),
        ],
      ),
    ],
    bottom: _tabBar(scan),
  );

  @override
  Widget build(BuildContext context) {
    final scan = ref.watch(scanControllerProvider);
    return ListenableBuilder(
      listenable: _selection,
      builder: (context, _) => PopScope(
        // Back clears the selection first.
        canPop: !_selection.active,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _selection.clear();
        },
        child: Scaffold(
          appBar: _selection.active ? _selectionBar(scan) : _normalBar(scan),
          body: TabBarView(
            controller: _tabs,
            children: [
              SongsList(selection: _selection, onScan: _scanDevice),
              const _AlbumsView(),
              const _ArtistsView(),
              const _FoldersView(),
              const _PlaylistsView(),
            ],
          ),
        ),
      ),
    );
  }
}

class _AlbumsView extends ConsumerWidget {
  const _AlbumsView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider);
    if (albums.isEmpty) {
      return const EmptyState(
        icon: Icons.album_outlined,
        title: 'No albums',
        message: 'Songs with album tags show up here.',
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.all(12),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 200,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 0.7,
      ),
      itemCount: albums.length,
      itemBuilder: (context, i) {
        final a = albums[i];
        return InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => TrackListScreen(
                title: a.name,
                subtitle: a.artist,
                coverPath: a.coverPath,
                tracks: a.tracks,
                numbered: true,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LayoutBuilder(
                builder: (_, box) => Artwork(
                  source: a.coverPath,
                  size: box.maxWidth,
                  radius: 12,
                  icon: Icons.album,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                a.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              Text(
                '${a.artist ?? 'Unknown artist'} · ${a.tracks.length}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ArtistsView extends ConsumerWidget {
  const _ArtistsView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final artists = ref.watch(artistsProvider);
    if (artists.isEmpty) {
      return const EmptyState(icon: Icons.person_outline, title: 'No artists');
    }
    return ListView.builder(
      itemCount: artists.length,
      itemBuilder: (context, i) {
        final a = artists[i];
        final cover = a.tracks
            .map((t) => t.coverPath)
            .whereType<String>()
            .firstOrNull;
        return ListTile(
          leading: Artwork(
            source: cover,
            size: 48,
            radius: 24,
            icon: Icons.person,
          ),
          title: Text(a.name),
          subtitle: Text(
            '${a.tracks.length} song${a.tracks.length == 1 ? '' : 's'}',
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  TrackListScreen(title: a.name, tracks: sortByAlbum(a.tracks)),
            ),
          ),
        );
      },
    );
  }
}

List<Track> sortByAlbum(List<Track> tracks) => [...tracks]
  ..sort((a, b) {
    final c = (a.album ?? '').compareTo(b.album ?? '');
    if (c != 0) return c;
    return (a.trackNumber ?? 9999).compareTo(b.trackNumber ?? 9999);
  });

class _FoldersView extends ConsumerWidget {
  const _FoldersView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final folders = ref.watch(foldersProvider);
    if (folders.isEmpty) {
      return const EmptyState(icon: Icons.folder_outlined, title: 'No folders');
    }
    return ListView.builder(
      itemCount: folders.length,
      itemBuilder: (context, i) {
        final f = folders[i];
        return ListTile(
          leading: const Icon(Icons.folder),
          title: Text(p.basename(f.name)),
          subtitle: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Text('${f.tracks.length}'),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  TrackListScreen(title: p.basename(f.name), tracks: f.tracks),
            ),
          ),
        );
      },
    );
  }
}

class _PlaylistsView extends ConsumerWidget {
  const _PlaylistsView();

  Future<void> _create(BuildContext context, WidgetRef ref) async {
    final name = await textInputDialog(
      context,
      title: 'New playlist',
      hint: 'Name',
      confirmLabel: 'Create',
    );
    if (name == null) return;
    try {
      await ref.read(trackRepositoryProvider).createPlaylist(name);
    } catch (_) {
      if (context.mounted)
        showSnack(context, 'A playlist named "$name" exists');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = ref.watch(playlistsProvider);
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'new-playlist',
        onPressed: () => _create(context, ref),
        icon: const Icon(Icons.add),
        label: const Text('New playlist'),
      ),
      body: playlists.when(
        loading: () => centeredSpinner,
        error: (e, _) => ErrorState(message: '$e'),
        data: (list) => list.isEmpty
            ? const EmptyState(
                icon: Icons.queue_music,
                title: 'No playlists',
                message:
                    'Create one here, or use "Add to playlist" from any '
                    'song\'s menu.',
              )
            : ListView.builder(
                padding: const EdgeInsets.only(bottom: 88),
                itemCount: list.length,
                itemBuilder: (context, i) {
                  final pl = list[i];
                  return ListTile(
                    leading: const Icon(Icons.queue_music),
                    title: Text(pl.name),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => PlaylistScreen(playlist: pl),
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }
}

/// Library search across title, artist, album and file name.
class TrackSearchDelegate extends SearchDelegate<void> {
  TrackSearchDelegate(this.ref) : super(searchFieldLabel: 'Search songs');
  final WidgetRef ref;

  List<Track> _matches() {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final all = ref.read(tracksProvider).valueOrNull ?? const [];
    return all
        .where(
          (t) =>
              trackTitle(t).toLowerCase().contains(q) ||
              (t.artist ?? '').toLowerCase().contains(q) ||
              (t.album ?? '').toLowerCase().contains(q) ||
              p.basename(t.path).toLowerCase().contains(q),
        )
        .toList();
  }

  @override
  List<Widget> buildActions(BuildContext context) => [
    if (query.isNotEmpty)
      IconButton(icon: const Icon(Icons.clear), onPressed: () => query = ''),
  ];

  @override
  Widget buildLeading(BuildContext context) =>
      BackButton(onPressed: () => close(context, null));

  @override
  Widget buildResults(BuildContext context) => _results(context);

  @override
  Widget buildSuggestions(BuildContext context) => _results(context);

  Widget _results(BuildContext context) {
    final list = _matches();
    if (query.trim().isEmpty) {
      return const EmptyState(icon: Icons.search, title: 'Search your library');
    }
    if (list.isEmpty) {
      return EmptyState(
        icon: Icons.search_off,
        title: 'No results for "$query"',
      );
    }
    return ListView.builder(
      itemCount: list.length,
      itemBuilder: (context, i) =>
          TrackTile(track: list[i], onTap: () => playTracks(ref, list, i)),
    );
  }
}
