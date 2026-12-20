/// Album / artist / folder track lists, playlist editor and the scan-folder
/// manager.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/prefs_service.dart';
import '../../../core/share/share_content.dart';
import '../../../core/ui/action_menu.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/folder_browser.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart'
    show musicScannerProvider, prefsProvider, trackRepositoryProvider;
import '../../player/presentation/mini_player.dart';
import '../application/music_providers.dart';
import 'track_widgets.dart';

/// A header with artwork and a list of songs (album, artist or folder).
class TrackListScreen extends ConsumerWidget {
  const TrackListScreen({
    super.key,
    required this.title,
    required this.tracks,
    this.subtitle,
    this.coverPath,
    this.numbered = false,
  });

  final String title;
  final String? subtitle;
  final String? coverPath;
  final List<Track> tracks;
  final bool numbered;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final total = tracks.fold<int>(0, (s, t) => s + (t.durationMs ?? 0));
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      bottomNavigationBar: const MiniPlayer(),
      body: ListView.builder(
        itemCount: tracks.length + 2,
        itemBuilder: (context, i) {
          if (i == 0) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Artwork(
                    source: coverPath,
                    size: 112,
                    radius: 12,
                    icon: numbered ? Icons.album : Icons.library_music,
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: Theme.of(context).textTheme.titleLarge,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (subtitle != null) Text(subtitle!),
                        const SizedBox(height: 4),
                        Text(
                          '${tracks.length} song${tracks.length == 1 ? '' : 's'}'
                          '${total > 0 ? ' · ${formatMs(total)}' : ''}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          }
          if (i == 1) return PlayShuffleBar(tracks: tracks);
          final t = tracks[i - 2];
          return TrackTile(
            track: t,
            showArt: !numbered,
            leadingNumber: numbered ? (t.trackNumber ?? i - 1) : null,
            onTap: () => playTracks(ref, tracks, i - 2),
          );
        },
      ),
    );
  }
}

/// Playlist: play, add songs, reorder (drag), remove songs, rename, delete.
class PlaylistScreen extends ConsumerWidget {
  const PlaylistScreen({super.key, required this.playlist});
  final Playlist playlist;

  void _addSongs(BuildContext context, String name) => Navigator.of(context)
      .push(
        MaterialPageRoute<void>(
          builder: (_) =>
              AddSongsScreen(playlistId: playlist.id, playlistName: name),
        ),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(trackRepositoryProvider);
    final tracks = ref.watch(playlistTracksProvider(playlist.id));
    final name =
        ref
            .watch(playlistsProvider)
            .valueOrNull
            ?.where((p) => p.id == playlist.id)
            .firstOrNull
            ?.name ??
        playlist.name;

    final loaded = tracks.valueOrNull ?? const <Track>[];
    return Scaffold(
      appBar: AppBar(
        title: Text(name),
        actions: [
          IconButton(
            tooltip: 'Add songs',
            icon: const Icon(Icons.playlist_add),
            onPressed: () => _addSongs(context, name),
          ),
          Builder(
            builder: (buttonContext) => IconButton(
              tooltip: 'Share playlist',
              icon: const Icon(Icons.share_outlined),
              onPressed: loaded.isEmpty
                  ? null
                  : () => shareWithFeedback(
                      buttonContext,
                      sharePlaylist(name, loaded),
                    ),
            ),
          ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'rename') {
                final n = await textInputDialog(
                  context,
                  title: 'Rename playlist',
                  initial: name,
                );
                if (n == null) return;
                try {
                  await repo.renamePlaylist(playlist.id, n);
                } catch (_) {
                  if (context.mounted) {
                    showSnack(context, 'A playlist named "$n" exists');
                  }
                }
              } else if (v == 'delete') {
                final ok = await confirmDialog(
                  context,
                  title: 'Delete "$name"?',
                  message: 'The songs stay in your library.',
                  confirmLabel: 'Delete',
                  destructive: true,
                );
                if (!ok) return;
                await repo.deletePlaylist(playlist.id);
                if (context.mounted) Navigator.pop(context);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'rename', child: Text('Rename')),
              PopupMenuItem(value: 'delete', child: Text('Delete playlist')),
            ],
          ),
        ],
      ),
      bottomNavigationBar: const MiniPlayer(),
      body: tracks.when(
        loading: () => centeredSpinner,
        error: (e, _) => ErrorState(message: '$e'),
        data: (list) {
          if (list.isEmpty) {
            return EmptyState(
              icon: Icons.playlist_add,
              title: 'Empty playlist',
              message:
                  'Pick songs from your library, or use "Add to playlist" '
                  'from any song\'s menu.',
              actionLabel: 'Add songs',
              onAction: () => _addSongs(context, name),
            );
          }
          return Column(
            children: [
              PlayShuffleBar(tracks: list),
              Expanded(
                child: ReorderableListView.builder(
                  itemCount: list.length,
                  onReorderItem: (oldIndex, newIndex) {
                    final ids = list.map((t) => t.id).toList();
                    final moved = ids.removeAt(oldIndex);
                    ids.insert(newIndex, moved);
                    repo.reorderPlaylist(playlist.id, ids);
                  },
                  itemBuilder: (context, i) {
                    final t = list[i];
                    return TrackTile(
                      key: ValueKey('pl-${t.id}'),
                      track: t,
                      onTap: () => playTracks(ref, list, i),
                      extraActions: [
                        ItemAction(
                          Icons.remove_circle_outline,
                          'Remove from playlist',
                          () => repo.removeFromPlaylist(playlist.id, t.id),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Folders scanned for music in addition to the app's own folders.
/// Library songs with check boxes and search, to add several to a
/// playlist at once. Songs already in it are shown ticked.
class AddSongsScreen extends ConsumerStatefulWidget {
  const AddSongsScreen({
    super.key,
    required this.playlistId,
    required this.playlistName,
  });

  final int playlistId;
  final String playlistName;

  @override
  ConsumerState<AddSongsScreen> createState() => _AddSongsScreenState();
}

class _AddSongsScreenState extends ConsumerState<AddSongsScreen> {
  final _search = TextEditingController();
  final _picked = <int>{};
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  static bool _matches(Track t, String q) =>
      q.isEmpty ||
      trackTitle(t).toLowerCase().contains(q) ||
      (t.artist?.toLowerCase().contains(q) ?? false) ||
      (t.album?.toLowerCase().contains(q) ?? false);

  Future<void> _add(List<Track> tracks) async {
    await addTracksToPlaylist(
      context,
      ref,
      tracks,
      widget.playlistId,
      widget.playlistName,
    );
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final all = ref.watch(tracksProvider).valueOrNull;
    final inPlaylist = {
      for (final t
          in ref.watch(playlistTracksProvider(widget.playlistId)).valueOrNull ??
              const <Track>[])
        t.id,
    };
    final q = _query.trim().toLowerCase();
    final shown = [
      for (final t in all ?? const <Track>[])
        if (_matches(t, q)) t,
    ];
    final picked = [
      for (final t in all ?? const <Track>[])
        if (_picked.contains(t.id)) t,
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text('Add to "${widget.playlistName}"'),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              controller: _search,
              onChanged: (v) => setState(() => _query = v),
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
              ),
            ),
          ),
        ),
      ),
      body: all == null
          ? centeredSpinner
          : shown.isEmpty
          ? const EmptyState(icon: Icons.search_off, title: 'No songs found')
          : ListView.builder(
              itemCount: shown.length,
              itemBuilder: (context, i) {
                final t = shown[i];
                final already = inPlaylist.contains(t.id);
                return CheckboxListTile(
                  value: already || _picked.contains(t.id),
                  onChanged: already
                      ? null
                      : (v) => setState(
                          () => v == true
                              ? _picked.add(t.id)
                              : _picked.remove(t.id),
                        ),
                  secondary: Artwork(source: t.coverPath, size: 40),
                  title: Text(
                    trackTitle(t),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    already
                        ? 'Already in the playlist'
                        : t.artist ?? 'Unknown artist',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                );
              },
            ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton.icon(
            onPressed: picked.isEmpty ? null : () => _add(picked),
            icon: const Icon(Icons.playlist_add),
            label: Text(
              picked.isEmpty
                  ? 'Tick the songs to add'
                  : 'Add ${songCount(picked.length)}',
            ),
          ),
        ),
      ),
    );
  }
}

class ScanFoldersScreen extends ConsumerStatefulWidget {
  const ScanFoldersScreen({super.key});

  @override
  ConsumerState<ScanFoldersScreen> createState() => _ScanFoldersScreenState();
}

class _ScanFoldersScreenState extends ConsumerState<ScanFoldersScreen> {
  List<String> get _folders =>
      ref.read(prefsProvider).getStringList(PrefsService.kScanFolders);

  Future<void> _add() async {
    final path = await pickFolder(context, title: 'Add music folder');
    if (path == null || !mounted) return;
    await ref.read(musicScannerProvider).addScanRoot(path);
    if (!mounted) return;
    setState(() {});
    ref.read(scanControllerProvider.notifier).scan();
  }

  Future<void> _remove(String path) async {
    await ref.read(musicScannerProvider).removeScanRoot(path);
    if (!mounted) return;
    setState(() {});
    // Prune songs that are no longer under any folder.
    ref.read(scanControllerProvider.notifier).scan();
  }

  @override
  Widget build(BuildContext context) {
    final folders = _folders;
    return Scaffold(
      appBar: AppBar(title: const Text('Music folders')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _add,
        icon: const Icon(Icons.create_new_folder_outlined),
        label: const Text('Add folder'),
      ),
      body: ListView(
        children: [
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('Always included'),
            subtitle: Text(
              'The app\'s Music, YouTube, SoundCloud, Podcasts '
              'and Recordings folders, and all music on SD cards.',
            ),
          ),
          const Divider(),
          if (folders.isEmpty)
            const ListTile(
              title: Text('No device folders yet'),
              subtitle: Text(
                'Use "Scan for music" on the Music tab to add '
                'Music and Download automatically, or add one here.',
              ),
            ),
          for (final f in folders)
            ListTile(
              leading: const Icon(Icons.folder),
              title: Text(f),
              trailing: IconButton(
                tooltip: 'Remove',
                icon: const Icon(Icons.close),
                onPressed: () => _remove(f),
              ),
            ),
        ],
      ),
    );
  }
}
