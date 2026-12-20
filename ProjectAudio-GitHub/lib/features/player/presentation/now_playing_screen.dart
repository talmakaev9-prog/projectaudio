/// Full-screen player: artwork, seek bar, transport controls, repeat,
/// shuffle, speed, sleep timer, share and the reorderable queue. Live radio
/// uses [LivePlayerView] (station, programme on air, volume, recording).
/// Drag down anywhere to close.
library;

import 'package:audio_service/audio_service.dart';
// Flutter's widgets library has its own RepeatMode; use the player's.
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../../../core/share/share_content.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/audio/audio_playback_handler.dart';
import '../../../data/audio/playback_source.dart';
import '../../../data/db/app_database.dart' show Track;
import '../../../main.dart' show audioHandlerProvider, trackRepositoryProvider;
import '../../music/presentation/track_widgets.dart' show showAddToPlaylist;
import '../application/player_providers.dart';
import 'equalizer_screen.dart';
import 'live_player_view.dart';

class NowPlayingScreen extends ConsumerStatefulWidget {
  const NowPlayingScreen({super.key});

  /// Slides up from the bottom; dragging down closes it.
  static Route<void> route() => PageRouteBuilder<void>(
    opaque: false,
    transitionDuration: const Duration(milliseconds: 280),
    reverseTransitionDuration: const Duration(milliseconds: 220),
    pageBuilder: (_, _, _) => const NowPlayingScreen(),
    transitionsBuilder: (_, animation, _, child) => SlideTransition(
      position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(
        CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        ),
      ),
      child: child,
    ),
  );

  @override
  ConsumerState<NowPlayingScreen> createState() => _NowPlayingScreenState();
}

/// Lets the user pull the whole sheet down to dismiss it. Works with the
/// scrollable content: the drag starts when the list is at the top.
class _DragToDismiss extends StatefulWidget {
  const _DragToDismiss({required this.child});
  final Widget child;

  @override
  State<_DragToDismiss> createState() => _DragToDismissState();
}

class _DragToDismissState extends State<_DragToDismiss>
    with SingleTickerProviderStateMixin {
  double _offset = 0;
  late final AnimationController _settle =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 200),
      )..addListener(
        () => setState(() => _offset = _settleFrom * (1 - _settle.value)),
      );
  double _settleFrom = 0;
  bool _closing = false;

  static const _dismissDistance = 140.0;
  static const _dismissVelocity = 900.0;

  @override
  void dispose() {
    _settle.dispose();
    super.dispose();
  }

  void _drag(double dy) {
    if (_closing) return;
    _settle.stop();
    setState(() => _offset = (_offset + dy).clamp(0.0, double.infinity));
  }

  void _end(double velocity) {
    if (_closing) return;
    if (_offset > _dismissDistance || velocity > _dismissVelocity) {
      _closing = true;
      Navigator.of(context).maybePop();
      return;
    }
    if (_offset == 0) return;
    _settleFrom = _offset;
    _settle.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height;
    final fade = (1 - _offset / height).clamp(0.0, 1.0);
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        // Pulling down while the content is already at the top.
        if (n is OverscrollNotification &&
            n.dragDetails != null &&
            n.overscroll < 0) {
          _drag(-n.overscroll);
        } else if (n is ScrollUpdateNotification &&
            n.dragDetails != null &&
            _offset > 0) {
          // Pushing back up while the sheet is pulled down.
          _drag(-(n.scrollDelta ?? 0));
        } else if (n is ScrollEndNotification && _offset > 0) {
          _end(n.dragDetails?.primaryVelocity ?? 0);
        }
        return false;
      },
      child: GestureDetector(
        // Drags that start outside the scroll view (top bar, handle).
        onVerticalDragUpdate: (d) => _drag(d.delta.dy),
        onVerticalDragEnd: (d) => _end(d.primaryVelocity ?? 0),
        child: Transform.translate(
          offset: Offset(0, _offset),
          child: Opacity(opacity: 0.4 + 0.6 * fade, child: widget.child),
        ),
      ),
    );
  }
}

class _NowPlayingScreenState extends ConsumerState<NowPlayingScreen> {
  /// While the user drags the seek bar.
  double? _dragMs;

  AudioPlaybackHandler get _handler => ref.read(audioHandlerProvider);

  void _cycleRepeat() {
    final next = switch (_handler.repeatMode) {
      RepeatMode.off => RepeatMode.all,
      RepeatMode.all => RepeatMode.one,
      RepeatMode.one => RepeatMode.off,
    };
    _handler.setRepeatModeInternal(next);
    setState(() {});
  }

  Future<void> _pickSpeed() async {
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0];
    final current = _handler.speed;
    final picked = await showModalBottomSheet<double>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final s in speeds)
              ListTile(
                title: Text('${s}x'),
                trailing: (s - current).abs() < 0.01
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(ctx, s),
              ),
          ],
        ),
      ),
    );
    if (picked != null) {
      await _handler.setSpeed(picked);
      if (mounted) setState(() {});
    }
  }

  Future<void> _addCurrentToPlaylist(String key) async {
    final track = await ref
        .read(trackRepositoryProvider)
        .byPath(key.substring('track:'.length));
    if (!mounted) return;
    if (track == null) {
      showSnack(context, 'Only songs in your library can go in a playlist');
      return;
    }
    await showAddToPlaylist(context, ref, [track]);
  }

  /// "End of episode" / "End of track" for the current item.
  String get _endOfItemLabel =>
      _handler.current?.kind == PlaybackKind.episode
      ? 'End of episode'
      : 'End of track';

  Future<void> _pickSleepTimer() async {
    const minutes = [5, 15, 30, 45, 60, 90, 120];
    const endOfItem = -1;
    final canEndOfItem = !(_handler.current?.isLive ?? true);
    final picked = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (_handler.sleepTimerEndsAt != null ||
                _handler.sleepAtEndOfItem)
              ListTile(
                leading: const Icon(Icons.timer_off),
                title: const Text('Turn off sleep timer'),
                onTap: () => Navigator.pop(ctx, 0),
              ),
            if (canEndOfItem)
              ListTile(
                leading: const Icon(Icons.last_page),
                title: Text(_endOfItemLabel),
                onTap: () => Navigator.pop(ctx, endOfItem),
              ),
            for (final m in minutes)
              ListTile(
                leading: const Icon(Icons.bedtime_outlined),
                title: Text(
                  m < 60
                      ? '$m minutes'
                      : '${m ~/ 60} h${m % 60 == 0 ? '' : ' ${m % 60} min'}',
                ),
                onTap: () => Navigator.pop(ctx, m),
              ),
          ],
        ),
      ),
    );
    if (picked == null) return;
    if (picked == 0) {
      _handler.cancelSleepTimer();
    } else if (picked == endOfItem) {
      _handler.sleepAtEnd();
    } else {
      _handler.startSleepTimer(Duration(minutes: picked));
    }
    if (!mounted) return;
    setState(() {});
    showSnack(context, switch (picked) {
      0 => 'Sleep timer off',
      endOfItem => _handler.current?.kind == PlaybackKind.episode
          ? 'Pausing at the end of this episode'
          : 'Pausing at the end of this track',
      _ => 'Pausing in $picked minutes',
    });
  }

  void _showQueue() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) =>
          const FractionallySizedBox(heightFactor: 0.8, child: QueueSheet()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final item = ref.watch(mediaItemProvider).valueOrNull;
    final theme = Theme.of(context);

    if (item == null) {
      return Scaffold(
        appBar: AppBar(),
        body: const EmptyState(
          icon: Icons.music_off,
          title: 'Nothing playing',
          message: 'Pick a song, station or episode to start listening.',
        ),
      );
    }

    final live = item.isLiveRadio;
    final appBar = AppBar(
      leading: IconButton(
        tooltip: 'Close',
        icon: const Icon(Icons.keyboard_arrow_down),
        onPressed: () => Navigator.pop(context),
      ),
      title: Column(
        children: [
          Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.outlineVariant,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Text(live ? 'Live radio' : 'Now playing'),
        ],
      ),
      centerTitle: true,
      actions: [
        IconButton(
          tooltip: live ? 'Stations' : 'Queue',
          icon: const Icon(Icons.queue_music),
          onPressed: _showQueue,
        ),
      ],
    );

    if (live) {
      return _DragToDismiss(
        child: Scaffold(
          appBar: appBar,
          body: SafeArea(
            child: LivePlayerView(
              item: item,
              onSleepTimer: _pickSleepTimer,
              sleepEndsAt: _handler.sleepTimerEndsAt,
            ),
          ),
        ),
      );
    }

    ref.watch(queueItemsProvider); // Next / Previous availability
    final state = ref.watch(playerStateProvider).valueOrNull;
    final position = ref.watch(positionProvider).valueOrNull ?? Duration.zero;
    final duration = ref.watch(durationProvider).valueOrNull;
    final playing = state?.playing ?? false;
    final busy =
        state?.processingState == ProcessingState.loading ||
        state?.processingState == ProcessingState.buffering;
    final seekable = duration != null && duration.inMilliseconds > 0;
    final repeat = _handler.repeatMode;
    final sleepOn =
        _handler.sleepTimerEndsAt != null || _handler.sleepAtEndOfItem;

    final total = duration ?? Duration.zero;
    final maxMs = seekable ? total.inMilliseconds.toDouble() : 1.0;
    final valueMs = seekable
        ? (_dragMs ?? position.inMilliseconds.toDouble()).clamp(0.0, maxMs)
        : 0.0;

    return _DragToDismiss(
      child: Scaffold(
        appBar: appBar,
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, box) {
              final art = (box.maxWidth - 64).clamp(120.0, 360.0);
              return SingleChildScrollView(
                physics: const ClampingScrollPhysics(),
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(
                  children: [
                    const SizedBox(height: 12),
                    Center(
                      child: Artwork(
                        source: item.artUri?.toString(),
                        size: art,
                        radius: 16,
                        icon: item.isStation ? Icons.radio : Icons.music_note,
                      ),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      item.title,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleLarge,
                    ),
                    const SizedBox(height: 4),
                    if (item.artist != null)
                      Text(
                        item.artist!,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyLarge?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    if (item.album != null && item.album != item.artist)
                      Text(
                        item.album!,
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    const SizedBox(height: 12),
                    if (seekable) ...[
                      Slider(
                        value: valueMs,
                        max: maxMs,
                        semanticFormatterCallback: (v) =>
                            formatDuration(Duration(milliseconds: v.round())),
                        onChanged: (v) => setState(() => _dragMs = v),
                        onChangeEnd: (v) async {
                          await _handler.seek(
                            Duration(milliseconds: v.round()),
                          );
                          if (mounted) setState(() => _dragMs = null);
                        },
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              formatDuration(
                                Duration(milliseconds: valueMs.round()),
                              ),
                            ),
                            Text(formatDuration(total)),
                          ],
                        ),
                      ),
                      if (item.extras?['kind'] == 'episode' ||
                          total >= const Duration(minutes: 20))
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            IconButton(
                              tooltip: 'Back 10 seconds',
                              icon: const Icon(Icons.replay_10),
                              onPressed: _handler.rewind,
                            ),
                            const SizedBox(width: 32),
                            IconButton(
                              tooltip: 'Forward 30 seconds',
                              icon: const Icon(Icons.forward_30),
                              onPressed: _handler.fastForward,
                            ),
                          ],
                        ),
                    ],
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        IconButton(
                          tooltip: switch (repeat) {
                            RepeatMode.off => 'Repeat: off',
                            RepeatMode.all => 'Repeat: all',
                            RepeatMode.one => 'Repeat: this song',
                          },
                          icon: Icon(
                            repeat == RepeatMode.one
                                ? Icons.repeat_one
                                : Icons.repeat,
                          ),
                          color: repeat == RepeatMode.off
                              ? null
                              : theme.colorScheme.primary,
                          onPressed: _cycleRepeat,
                        ),
                        IconButton(
                          iconSize: 36,
                          tooltip: 'Previous',
                          icon: const Icon(Icons.skip_previous),
                          onPressed: _handler.canSkipPrevious
                              ? _handler.skipToPrevious
                              : null,
                        ),
                        SizedBox.square(
                          dimension: 72,
                          child: busy
                              ? const Padding(
                                  padding: EdgeInsets.all(18),
                                  child: CircularProgressIndicator(),
                                )
                              : IconButton.filled(
                                  iconSize: 40,
                                  tooltip: playing ? 'Pause' : 'Play',
                                  icon: Icon(
                                    playing ? Icons.pause : Icons.play_arrow,
                                  ),
                                  onPressed: playing
                                      ? _handler.pause
                                      : _handler.play,
                                ),
                        ),
                        IconButton(
                          iconSize: 36,
                          tooltip: 'Next',
                          icon: const Icon(Icons.skip_next),
                          onPressed: _handler.canSkipNext
                              ? _handler.skipToNext
                              : null,
                        ),
                        IconButton(
                          tooltip: 'Shuffle upcoming',
                          icon: const Icon(Icons.shuffle),
                          color: _handler.shuffleEnabled
                              ? theme.colorScheme.primary
                              : null,
                          onPressed: () async {
                            await _handler.shuffleUpcoming();
                            if (!context.mounted) return;
                            setState(() {});
                            showSnack(context, 'Upcoming songs shuffled');
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      children: [
                        TextButton.icon(
                          onPressed: _pickSpeed,
                          icon: const Icon(Icons.speed),
                          label: Text('${_handler.speed}x'),
                        ),
                        TextButton.icon(
                          onPressed: _pickSleepTimer,
                          icon: Icon(
                            sleepOn ? Icons.bedtime : Icons.bedtime_outlined,
                          ),
                          label: Text(
                            _handler.sleepAtEndOfItem
                                ? _endOfItemLabel
                                : sleepOn
                                ? 'Until ${TimeOfDay.fromDateTime(_handler.sleepTimerEndsAt!).format(context)}'
                                : 'Sleep timer',
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () => Navigator.of(
                            context,
                          ).push(EqualizerScreen.route()),
                          icon: const Icon(Icons.equalizer),
                          label: const Text('EQ'),
                        ),
                        if (item.id.startsWith('track:'))
                          TextButton.icon(
                            onPressed: () => _addCurrentToPlaylist(item.id),
                            icon: const Icon(Icons.playlist_add),
                            label: const Text('Playlist'),
                          ),
                        Builder(
                          builder: (buttonContext) => TextButton.icon(
                            onPressed: () => _shareCurrent(buttonContext),
                            icon: const Icon(Icons.share_outlined),
                            label: const Text('Share'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// Local songs / downloads go as the file; streamed episodes as the link.
  void _shareCurrent(BuildContext context) {
    final src = _handler.current;
    if (src == null) return;
    final remote = !src.isLocal;
    shareWithFeedback(
      context,
      remote
          ? shareEpisode(
              title: src.title,
              showTitle: src.album,
              audioUrl: src.uri,
            )
          : ShareContent(
              title: src.title,
              text: [
                src.title,
                if (src.artist != null) src.artist!,
              ].join(' — '),
              files: [src.uri],
            ),
    );
  }
}

/// Reorderable list of the play queue. Swipe to remove, tap to jump.
class QueueSheet extends ConsumerWidget {
  const QueueSheet({super.key});

  static const _trackKey = 'track:';

  /// Library songs of the queue, in queue order, into a new or existing
  /// playlist. Files outside the library and stations are left out.
  Future<void> _saveAsPlaylist(
    BuildContext context,
    WidgetRef ref,
    List<MediaItem> items,
  ) async {
    final repo = ref.read(trackRepositoryProvider);
    final tracks = <Track>[];
    for (final it in items) {
      if (!it.id.startsWith(_trackKey)) continue;
      final t = await repo.byPath(it.id.substring(_trackKey.length));
      if (t != null) tracks.add(t);
    }
    if (!context.mounted) return;
    if (tracks.isEmpty) {
      showSnack(context, 'Only songs in your library can go in a playlist');
      return;
    }
    await showAddToPlaylist(context, ref, tracks);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items =
        ref.watch(queueItemsProvider).valueOrNull ?? const <MediaItem>[];
    final current = ref.watch(mediaItemProvider).valueOrNull;
    final handler = ref.read(audioHandlerProvider);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
          child: Row(
            children: [
              Text(
                '${(current?.isLiveRadio ?? false) ? 'Stations' : 'Queue'}'
                ' · ${items.length}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const Spacer(),
              if (items.any((it) => it.id.startsWith(_trackKey)))
                TextButton(
                  onPressed: () => _saveAsPlaylist(context, ref, items),
                  child: const Text('Save as playlist'),
                ),
              if (items.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    await handler.clearQueue();
                    if (context.mounted) Navigator.pop(context);
                  },
                  child: const Text('Clear'),
                ),
            ],
          ),
        ),
        Expanded(
          child: items.isEmpty
              ? const EmptyState(
                  icon: Icons.queue_music,
                  title: 'The queue is empty',
                )
              : ReorderableListView.builder(
                  itemCount: items.length,
                  onReorderItem: (oldIndex, newIndex) =>
                      handler.move(oldIndex, newIndex),
                  itemBuilder: (context, i) {
                    final it = items[i];
                    final isCurrent = it.id == current?.id;
                    return Dismissible(
                      key: ValueKey('q-$i-${it.id}'),
                      direction: DismissDirection.endToStart,
                      background: Container(
                        color: Theme.of(context).colorScheme.errorContainer,
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.only(right: 24),
                        child: const Icon(Icons.delete_outline),
                      ),
                      onDismissed: (_) => handler.removeAt(i),
                      child: ListTile(
                        leading: Artwork(
                          source: it.artUri?.toString(),
                          size: 40,
                          icon: it.isStation ? Icons.radio : Icons.music_note,
                        ),
                        title: Text(
                          it.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: isCurrent
                              ? TextStyle(
                                  color: Theme.of(context).colorScheme.primary,
                                  fontWeight: FontWeight.bold,
                                )
                              : null,
                        ),
                        subtitle: it.artist == null
                            ? null
                            : Text(
                                it.artist!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                        trailing: isCurrent
                            ? const Icon(Icons.graphic_eq)
                            : const Icon(Icons.drag_handle),
                        onTap: () => handler.skipToQueueItem(i),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
