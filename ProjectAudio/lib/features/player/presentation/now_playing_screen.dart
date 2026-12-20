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
import '../../../core/ui/app_theme.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/motion.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/audio/audio_playback_handler.dart';
import '../../../data/audio/equalizer.dart' show EqTarget;
import '../../../data/audio/playback_source.dart';
import '../../../data/db/app_database.dart' show Track;
import '../../../main.dart'
    show audioHandlerProvider, equalizerProvider, trackRepositoryProvider;
import '../../music/presentation/track_widgets.dart' show showAddToPlaylist;
import '../application/artwork_palette.dart';
import '../application/player_providers.dart';
import 'equalizer_screen.dart';
import 'live_player_view.dart';
import 'track_swipe.dart';

class NowPlayingScreen extends ConsumerStatefulWidget {
  const NowPlayingScreen({super.key});

  /// Slides up from the bottom; dragging down closes it. Instant while
  /// animations are off.
  static Route<void> route(BuildContext context) {
    final motion = MotionScope.read(context);
    return PageRouteBuilder<void>(
      opaque: false,
      transitionDuration: motion.slow,
      reverseTransitionDuration: motion.medium,
      pageBuilder: (_, _, _) => const NowPlayingScreen(),
      transitionsBuilder: (_, animation, _, child) => SlideTransition(
        position: Tween(begin: const Offset(0, 1), end: Offset.zero).animate(
          CurvedAnimation(
            parent: animation,
            curve: motion.enter,
            reverseCurve: motion.exit,
          ),
        ),
        child: child,
      ),
    );
  }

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
  /// The sheet's offset in pixels. A notifier, not setState: a drag moves
  /// the already-painted page (one layer transform per frame) instead of
  /// rebuilding the whole Now Playing tree 60–120 times a second.
  final ValueNotifier<double> _offset = ValueNotifier(0);
  late final AnimationController _settle = AnimationController(vsync: this)
    ..addListener(
      () => _offset.value = _settleFrom * (1 - _settle.value),
    );
  double _settleFrom = 0;
  bool _closing = false;

  static const _dismissDistance = 140.0;
  static const _dismissVelocity = 900.0;

  @override
  void dispose() {
    _settle.dispose();
    _offset.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _settle.duration = context.motion.of(const Duration(milliseconds: 220));
  }

  void _drag(double dy) {
    if (_closing) return;
    _settle.stop();
    _offset.value = (_offset.value + dy).clamp(0.0, double.infinity);
  }

  void _end(double velocity) {
    if (_closing) return;
    if (_offset.value > _dismissDistance || velocity > _dismissVelocity) {
      _closing = true;
      Navigator.of(context).maybePop();
      return;
    }
    if (_offset.value == 0) return;
    _settleFrom = _offset.value;
    if (_settle.duration == Duration.zero) {
      _offset.value = 0;
      return;
    }
    _settle.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height;
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        // Pulling down while the content is already at the top.
        if (n is OverscrollNotification &&
            n.dragDetails != null &&
            n.overscroll < 0) {
          _drag(-n.overscroll);
        } else if (n is ScrollUpdateNotification &&
            n.dragDetails != null &&
            _offset.value > 0) {
          // Pushing back up while the sheet is pulled down.
          _drag(-(n.scrollDelta ?? 0));
        } else if (n is ScrollEndNotification && _offset.value > 0) {
          _end(n.dragDetails?.primaryVelocity ?? 0);
        }
        return false;
      },
      child: GestureDetector(
        // Drags that start outside the scroll view (top bar, handle).
        onVerticalDragUpdate: (d) => _drag(d.delta.dy),
        onVerticalDragEnd: (d) => _end(d.primaryVelocity ?? 0),
        child: ValueListenableBuilder<double>(
          valueListenable: _offset,
          // The page is built once and kept in its own layer; each frame
          // only moves it. No Opacity here: fading the whole screen forces
          // an offscreen copy of it every frame.
          child: RepaintBoundary(child: widget.child),
          builder: (context, offset, child) => Transform.translate(
            offset: Offset(0, offset),
            child: Transform.scale(
              // A slight shrink gives the same "letting go" cue as the old
              // fade, without the offscreen pass.
              scale: 1 - 0.06 * (offset / height).clamp(0.0, 1.0),
              alignment: Alignment.topCenter,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

class _NowPlayingScreenState extends ConsumerState<NowPlayingScreen> {
  /// Last cover colour, kept while the next one is computed.
  Color? _glow;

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
      sheetAnimationStyle: context.motion.sheet,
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
      sheetAnimationStyle: context.motion.sheet,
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
      sheetAnimationStyle: context.motion.sheet,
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
    final duration = ref.watch(durationProvider).valueOrNull;
    final playing = state?.playing ?? false;
    final busy =
        state?.processingState == ProcessingState.loading ||
        state?.processingState == ProcessingState.buffering;
    final repeat = _handler.repeatMode;
    final sleepOn =
        _handler.sleepTimerEndsAt != null || _handler.sleepAtEndOfItem;
    final total = duration ?? Duration.zero;
    final motion = context.motion;

    // A soft glow behind the cover in its main colour. Controls keep the
    // app's own colours, so buttons don't change hue from song to song.
    // While the next cover's colour is being worked out, the previous glow
    // stays (no flash back to amber in between), and the change is a slow
    // cross-fade.
    final art = ref
        .watch(
          artworkSchemeProvider((item.artUri?.toString(), theme.brightness)),
        )
        .valueOrNull;
    if (art != null) _glow = art.primary;
    final glow = _glow ?? theme.colorScheme.primary;
    final eqTarget = EqTarget.fromKind(item.extras?['kind']);
    final eq = ref.watch(equalizerProvider);

    return _DragToDismiss(
      child: AnimatedContainer(
          duration: motion.of(const Duration(milliseconds: 600)),
          curve: motion.enter,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color.alphaBlend(
                  glow.withValues(alpha: 0.18),
                  theme.colorScheme.surface,
                ),
                theme.colorScheme.surface,
              ],
              stops: const [0, 0.7],
            ),
          ),
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              leading: appBar.leading,
              title: appBar.title,
              centerTitle: true,
              actions: appBar.actions,
            ),
            body: SafeArea(
              child: LayoutBuilder(
                builder: (context, box) {
                  final art = (box.maxWidth - 56).clamp(120.0, 380.0);
                  return SingleChildScrollView(
                    physics: const ClampingScrollPhysics(),
                    padding: const EdgeInsets.symmetric(horizontal: 28),
                    child: Column(
                      children: [
                        const SizedBox(height: 8),
                        // Swipe the cover: left = next, right = previous.
                        // Own layer: the cover's large blurred shadow is
                        // drawn once, not again on every seek-bar tick.
                        RepaintBoundary(
                          child: TrackSwipe(
                          onNext: _handler.skipToNext,
                          onPrevious: _handler.skipToPrevious,
                          canNext: _handler.canSkipNext,
                          canPrevious: _handler.canSkipPrevious,
                          child: Center(
                            child: AnimatedScale(
                              // The cover sits back a little while paused.
                              scale: playing || busy ? 1 : 0.92,
                              duration: motion.medium,
                              curve: motion.enter,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(
                                    AppTheme.radiusL,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: glow.withValues(
                                        alpha: 0.3,
                                      ),
                                      blurRadius: 28,
                                      offset: const Offset(0, 14),
                                    ),
                                  ],
                                ),
                                child: Artwork(
                                  source: item.artUri?.toString(),
                                  size: art,
                                  radius: AppTheme.radiusL,
                                  icon: item.isStation
                                      ? Icons.radio
                                      : Icons.music_note,
                                ),
                              ),
                            ),
                          ),
                          ),
                        ),
                        const SizedBox(height: 28),
                        AnimatedSwitcher(
                          duration: motion.fast,
                          child: _TitleBlock(key: ValueKey(item.id), item: item),
                        ),
                        const SizedBox(height: 16),
                        if (total > Duration.zero)
                          RepaintBoundary(child: _SeekBar(handler: _handler)),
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
                        const SizedBox(height: 8),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            IconButton(
                              tooltip: 'Shuffle upcoming',
                              icon: const Icon(Icons.shuffle_rounded),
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
                            IconButton(
                              iconSize: 40,
                              tooltip: 'Previous',
                              icon: const Icon(Icons.skip_previous_rounded),
                              onPressed: _handler.canSkipPrevious
                                  ? _handler.skipToPrevious
                                  : null,
                            ),
                            _PlayButton(
                              playing: playing,
                              busy: busy,
                              onPressed: playing
                                  ? _handler.pause
                                  : _handler.play,
                            ),
                            IconButton(
                              iconSize: 40,
                              tooltip: 'Next',
                              icon: const Icon(Icons.skip_next_rounded),
                              onPressed: _handler.canSkipNext
                                  ? _handler.skipToNext
                                  : null,
                            ),
                            IconButton(
                              tooltip: switch (repeat) {
                                RepeatMode.off => 'Repeat: off',
                                RepeatMode.all => 'Repeat: all',
                                RepeatMode.one => 'Repeat: this song',
                              },
                              icon: Icon(
                                repeat == RepeatMode.one
                                    ? Icons.repeat_one_rounded
                                    : Icons.repeat_rounded,
                              ),
                              color: repeat == RepeatMode.off
                                  ? null
                                  : theme.colorScheme.primary,
                              onPressed: _cycleRepeat,
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _Pill(
                              icon: Icons.speed_rounded,
                              label: '${_handler.speed}x',
                              onTap: _pickSpeed,
                            ),
                            _Pill(
                              icon: sleepOn
                                  ? Icons.bedtime
                                  : Icons.bedtime_outlined,
                              active: sleepOn,
                              label: _handler.sleepAtEndOfItem
                                  ? _endOfItemLabel
                                  : sleepOn
                                  ? 'Until ${TimeOfDay.fromDateTime(_handler.sleepTimerEndsAt!).format(context)}'
                                  : 'Sleep',
                              onTap: _pickSleepTimer,
                            ),
                            ListenableBuilder(
                              listenable: eq,
                              builder: (context, _) {
                                final maxBass = eq
                                    .settingsFor(eqTarget)
                                    .isMaxBass;
                                return _Pill(
                                  icon: Icons.graphic_eq_rounded,
                                  label: maxBass ? 'Max Bass' : 'EQ',
                                  active: maxBass,
                                  onTap: () => Navigator.of(
                                    context,
                                  ).push(EqualizerScreen.route()),
                                  onLongPress: eq.available
                                      ? () async {
                                          await eq.setMaxBass(
                                            eqTarget,
                                            !maxBass,
                                          );
                                          if (!context.mounted) return;
                                          showSnack(
                                            context,
                                            maxBass
                                                ? 'Max Bass off'
                                                : 'Max Bass on',
                                          );
                                        }
                                      : null,
                                );
                              },
                            ),
                            if (item.id.startsWith('track:'))
                              _Pill(
                                icon: Icons.playlist_add_rounded,
                                label: 'Playlist',
                                onTap: () => _addCurrentToPlaylist(item.id),
                              ),
                            Builder(
                              builder: (buttonContext) => _Pill(
                                icon: Icons.ios_share_rounded,
                                label: 'Share',
                                onTap: () => _shareCurrent(buttonContext),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 28),
                      ],
                    ),
                  );
                },
              ),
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

class _TitleBlock extends StatelessWidget {
  const _TitleBlock({super.key, required this.item});
  final MediaItem item;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        Text(
          item.title,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.headlineSmall,
        ),
        const SizedBox(height: 6),
        if (item.artist != null)
          Text(
            item.artist!,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        if (item.album != null && item.album != item.artist)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              item.album!,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}

/// Seek bar + times. Its own widget: position ticks rebuild only this.
class _SeekBar extends ConsumerStatefulWidget {
  const _SeekBar({required this.handler});
  final AudioPlaybackHandler handler;

  @override
  ConsumerState<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends ConsumerState<_SeekBar> {
  /// While the user drags the seek bar.
  double? _dragMs;

  @override
  Widget build(BuildContext context) {
    final position = ref.watch(positionProvider).valueOrNull ?? Duration.zero;
    final total = ref.watch(durationProvider).valueOrNull ?? Duration.zero;
    final maxMs = total.inMilliseconds.toDouble().clamp(1.0, double.infinity);
    final valueMs = (_dragMs ?? position.inMilliseconds.toDouble()).clamp(
      0.0,
      maxMs,
    );
    final theme = Theme.of(context);
    final times = theme.textTheme.labelMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Column(
      children: [
        Slider(
          value: valueMs,
          max: maxMs,
          semanticFormatterCallback: (v) =>
              formatDuration(Duration(milliseconds: v.round())),
          onChanged: (v) => setState(() => _dragMs = v),
          onChangeEnd: (v) async {
            await widget.handler.seek(Duration(milliseconds: v.round()));
            if (mounted) setState(() => _dragMs = null);
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                formatDuration(Duration(milliseconds: valueMs.round())),
                style: times,
              ),
              Text('-${formatDuration(total - Duration(milliseconds: valueMs.round()))}', style: times),
            ],
          ),
        ),
      ],
    );
  }
}

/// The big round play / pause button; the icon morphs between states.
class _PlayButton extends StatelessWidget {
  const _PlayButton({
    required this.playing,
    required this.busy,
    required this.onPressed,
  });

  final bool playing;
  final bool busy;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final motion = context.motion;
    return SizedBox.square(
      dimension: 76,
      child: Material(
        color: scheme.primary,
        shape: const CircleBorder(),
        elevation: 4,
        shadowColor: scheme.primary.withValues(alpha: 0.5),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: busy ? null : onPressed,
          child: Tooltip(
            message: playing ? 'Pause' : 'Play',
            child: Center(
              child: AnimatedSwitcher(
                duration: motion.fast,
                transitionBuilder: (child, a) =>
                    ScaleTransition(scale: a, child: child),
                child: busy
                    ? SizedBox.square(
                        key: const ValueKey('busy'),
                        dimension: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 3,
                          color: scheme.onPrimary,
                        ),
                      )
                    : Icon(
                        playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        key: ValueKey(playing),
                        size: 42,
                        color: scheme.onPrimary,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Small rounded action under the transport (speed, sleep, EQ, …).
class _Pill extends StatelessWidget {
  const _Pill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = active ? scheme.onPrimaryContainer : scheme.onSurface;
    return AnimatedContainer(
      duration: context.motion.fast,
      decoration: BoxDecoration(
        color: active
            ? scheme.primaryContainer
            : scheme.onSurface.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(100),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(100),
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: fg),
              const SizedBox(width: 6),
              Text(
                label,
                style: Theme.of(
                  context,
                ).textTheme.labelLarge?.copyWith(color: fg),
              ),
            ],
          ),
        ),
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
