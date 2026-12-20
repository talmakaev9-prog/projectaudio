/// Reusable song row, the song actions (one list for the ⋮ menu,
/// right-click and multi-select), and the "add to playlist" sheet.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/prefs_service.dart';
import '../../../core/share/share_content.dart';
import '../../../core/ui/action_menu.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart'
    show audioHandlerProvider, prefsProvider, trackRepositoryProvider;
import '../../files/presentation/delete_with_undo.dart';
import '../../player/application/player_providers.dart';
import '../application/music_providers.dart';
import '../../../core/ui/motion.dart';

/// Replaces the queue with [tracks] and plays [index].
Future<void> playTracks(
  WidgetRef ref,
  List<Track> tracks,
  int index, {
  bool shuffle = false,
}) async {
  if (tracks.isEmpty) return;
  final sources = tracks.map(trackSource).toList();
  if (shuffle) {
    sources.shuffle();
    index = 0;
  }
  await ref.read(audioHandlerProvider).setQueue(sources, index: index);
}

/// Inserts [tracks] right after the current item, in order.
Future<void> playTracksNext(WidgetRef ref, List<Track> tracks) async {
  final handler = ref.read(audioHandlerProvider);
  for (final t in tracks.reversed) {
    await handler.playNext(trackSource(t));
  }
}

Future<void> enqueueTracks(WidgetRef ref, List<Track> tracks) async {
  final handler = ref.read(audioHandlerProvider);
  for (final t in tracks) {
    await handler.enqueue(trackSource(t));
  }
}

String songCount(int n) => n == 1 ? '1 song' : '$n songs';

/// Removes the files from the device (with Undo).
Future<bool> deleteTracks(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks,
) {
  return deleteWithUndo(
    context,
    ref,
    [for (final t in tracks) t.path],
    what: tracks.length == 1
        ? '"${trackTitle(tracks.single)}"'
        : songCount(tracks.length),
  );
}

/// Everything you can do with one song. [extra] goes before Delete.
List<ItemAction> trackActions(
  BuildContext context,
  WidgetRef ref,
  Track track, {
  List<ItemAction> extra = const [],
}) {
  final last = ref.read(lastPlaylistProvider);
  return [
    ItemAction(Icons.playlist_play, 'Play next', () async {
      await playTracksNext(ref, [track]);
      if (context.mounted) showSnack(context, 'Playing next');
    }),
    ItemAction(Icons.queue_music, 'Add to queue', () async {
      await enqueueTracks(ref, [track]);
      if (context.mounted) showSnack(context, 'Added to queue');
    }),
    if (last != null)
      ItemAction(
        Icons.playlist_add_check,
        'Add to "${last.name}"',
        () => addTracksToPlaylist(context, ref, [track], last.id, last.name),
      ),
    ItemAction(
      Icons.playlist_add,
      'Add to playlist…',
      () => showAddToPlaylist(context, ref, [track]),
    ),
    ItemAction(
      Icons.share_outlined,
      'Share',
      () => shareWithFeedback(context, shareTracks([track])),
    ),
    ItemAction(
      Icons.info_outline,
      'Details',
      () => TrackTile.showInfo(context, track),
    ),
    ...extra,
    ItemAction(
      Icons.delete_outline,
      'Delete from device',
      () => deleteTracks(context, ref, [track]),
      destructive: true,
    ),
  ];
}

class TrackTile extends ConsumerWidget {
  const TrackTile({
    super.key,
    required this.track,
    required this.onTap,
    this.showArt = true,
    this.leadingNumber,
    this.extraActions = const [],
    this.selectionMode = false,
    this.selected = false,
    this.onLongPress,
  });

  final Track track;
  final VoidCallback onTap;
  final bool showArt;
  final int? leadingNumber;

  /// Extra menu entries (e.g. "Remove from playlist").
  final List<ItemAction> extraActions;

  /// Multi-select is on: a checkbox replaces the artwork, tap toggles.
  final bool selectionMode;
  final bool selected;

  /// Long-press (touch) — usually starts multi-select.
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(mediaItemProvider).valueOrNull;
    final isCurrent = current?.id == 'track:${track.path}';
    final scheme = Theme.of(context).colorScheme;
    final subtitle = [
      track.artist ?? 'Unknown artist',
      if (track.album != null) track.album!,
    ].join(' · ');
    final dur = formatMs(track.durationMs);

    final Widget? leading;
    if (selectionMode) {
      leading = SizedBox(
        width: showArt ? 48 : 32,
        child: Checkbox(
          value: selected,
          semanticLabel: 'Select ${trackTitle(track)}',
          onChanged: (_) => onTap(),
        ),
      );
    } else if (leadingNumber != null) {
      leading = SizedBox(
        width: 32,
        child: Center(
          child: isCurrent
              ? Icon(Icons.graphic_eq, color: scheme.primary)
              : Text(
                  '$leadingNumber',
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
        ),
      );
    } else {
      leading = showArt ? Artwork(source: track.coverPath, size: 48) : null;
    }

    return ContextMenuRegion(
      onContextMenu: (at) => showActionMenu(
        context,
        trackActions(context, ref, track, extra: extraActions),
        at: at,
      ),
      child: ListTile(
        onTap: onTap,
        onLongPress: onLongPress,
        selected: selected,
        selectedTileColor: scheme.secondaryContainer.withValues(alpha: 0.5),
        leading: leading,
        title: Text(
          trackTitle(track),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: isCurrent
              ? TextStyle(color: scheme.primary, fontWeight: FontWeight.w600)
              : null,
        ),
        subtitle: Text(
          dur == null ? subtitle : '$subtitle · $dur',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: selectionMode
            ? null
            : Builder(
                builder: (buttonContext) => IconButton(
                  tooltip: 'More',
                  icon: const Icon(Icons.more_vert),
                  onPressed: () => showActionMenu(
                    buttonContext,
                    trackActions(context, ref, track, extra: extraActions),
                  ),
                ),
              ),
      ),
    );
  }

  static void showInfo(BuildContext context, Track t) {
    showDialog<void>(
      context: context,
      animationStyle: context.motion.dialog,
      builder: (ctx) => AlertDialog(
        title: Text(trackTitle(t)),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (label, value) in [
                ('Artist', t.artist),
                ('Album', t.album),
                ('Genre', t.genre),
                ('Year', t.year?.toString()),
                ('Track', t.trackNumber?.toString()),
                ('Length', formatMs(t.durationMs)),
                ('Plays', '${t.playCount}'),
                ('File', t.path),
              ])
                if (value != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: SelectableText('$label: $value'),
                  ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}

Future<void> showAddToPlaylist(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks,
) async {
  if (tracks.isEmpty) return;
  final repo = ref.read(trackRepositoryProvider);
  final members = await repo.playlistMembership();
  final lastId = ref.read(lastPlaylistIdProvider);
  // The playlist used last comes first; the rest by name.
  final byName = await repo.playlists();
  final playlists = [
    ...byName.where((pl) => pl.id == lastId),
    ...byName.where((pl) => pl.id != lastId),
  ];
  if (!context.mounted) return;
  final ids = {for (final t in tracks) t.id};

  Widget playlistTile(BuildContext ctx, Playlist pl) {
    final inIt = members[pl.id] ?? const <int>{};
    final all = inIt.containsAll(ids);
    return ListTile(
      leading: Icon(pl.id == lastId ? Icons.history : Icons.queue_music),
      title: Text(pl.name),
      subtitle: Text(
        all
            ? '${songCount(inIt.length)} · already in it'
            : songCount(inIt.length),
      ),
      trailing: all ? const Icon(Icons.check) : null,
      onTap: () => Navigator.pop(ctx, pl.id),
    );
  }

  final picked = await showModalBottomSheet<int>(
    context: context,
    sheetAnimationStyle: context.motion.sheet,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(ctx).height * 0.7,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Add ${songCount(tracks.length)} to…',
                style: Theme.of(ctx).textTheme.titleMedium,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.add),
              title: const Text('New playlist'),
              onTap: () => Navigator.pop(ctx, -1),
            ),
            for (final pl in playlists) playlistTile(ctx, pl),
          ],
        ),
      ),
    ),
  );
  if (picked == null || !context.mounted) return;
  if (picked != -1) {
    final pl = playlists.firstWhere((p) => p.id == picked);
    await addTracksToPlaylist(context, ref, tracks, pl.id, pl.name);
    return;
  }
  final name = await textInputDialog(
    context,
    title: 'New playlist',
    hint: 'Name',
    confirmLabel: 'Create',
  );
  if (name == null || !context.mounted) return;
  final int playlistId;
  try {
    playlistId = await repo.createPlaylist(name);
  } catch (_) {
    if (context.mounted) showSnack(context, 'A playlist named "$name" exists');
    return;
  }
  if (!context.mounted) return;
  await addTracksToPlaylist(context, ref, tracks, playlistId, name);
}

/// Adds [tracks] (skipping songs already there) and remembers the playlist
/// for the one-tap "Add to …" in song menus.
Future<void> addTracksToPlaylist(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks,
  int playlistId,
  String playlistName,
) async {
  final repo = ref.read(trackRepositoryProvider);
  final members = await repo.playlistMembership();
  final already = members[playlistId] ?? const <int>{};
  final added = [
    for (final t in tracks)
      if (!already.contains(t.id)) t,
  ];
  for (final t in added) {
    await repo.addToPlaylist(playlistId, t.id);
  }
  ref.read(lastPlaylistIdProvider.notifier).state = playlistId;
  await ref
      .read(prefsProvider)
      .setInt(PrefsService.kLastPlaylistId, playlistId);
  if (!context.mounted) return;
  showSnack(
    context,
    added.isEmpty
        ? (tracks.length == 1
              ? 'Already in "$playlistName"'
              : 'All already in "$playlistName"')
        : 'Added ${songCount(added.length)} to "$playlistName"',
  );
}

/// "Play all" + "Shuffle" buttons above a track list.
class PlayShuffleBar extends ConsumerWidget {
  const PlayShuffleBar({super.key, required this.tracks});
  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: tracks.isEmpty
                  ? null
                  : () => playTracks(ref, tracks, 0),
              icon: const Icon(Icons.play_arrow),
              label: const Text('Play'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: tracks.isEmpty
                  ? null
                  : () => playTracks(ref, tracks, 0, shuffle: true),
              icon: const Icon(Icons.shuffle),
              label: const Text('Shuffle'),
            ),
          ),
        ],
      ),
    );
  }
}
