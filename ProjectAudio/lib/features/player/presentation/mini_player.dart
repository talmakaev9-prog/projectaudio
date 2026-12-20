/// Compact player card shown above the navigation bar while something is
/// loaded. Tap opens the full Now Playing screen; swipe left / right skips.
library;

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../../../core/ui/app_theme.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/motion.dart';
import '../../../main.dart' show audioHandlerProvider;
import '../../recording/application/recorder.dart';
import '../application/player_providers.dart';
import 'now_playing_screen.dart';
import 'track_swipe.dart';

class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = ref.watch(mediaItemProvider).valueOrNull;
    final motion = context.motion;
    return AnimatedSize(
      duration: motion.medium,
      curve: motion.enter,
      alignment: Alignment.bottomCenter,
      child: item == null ? const SizedBox(width: double.infinity) : _Bar(item),
    );
  }
}

/// Floating card above the navigation bar. Tap: Now Playing. Swipe left /
/// right: next / previous.
class _Bar extends ConsumerWidget {
  const _Bar(this.item);
  final MediaItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final handler = ref.read(audioHandlerProvider);
    // Rebuild when the queue changes so Next enables / disables correctly.
    ref.watch(queueItemsProvider);
    final state = ref.watch(playerStateProvider).valueOrNull;
    final live = item.isLiveRadio;
    final icy = live ? ref.watch(icyTitleProvider).valueOrNull : null;
    final reconnecting =
        live && (ref.watch(reconnectingProvider).valueOrNull ?? false);
    final recording = ref.watch(radioRecorderProvider) != null;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final motion = context.motion;

    final playing = state?.playing ?? false;
    final busy =
        state?.processingState == ProcessingState.loading ||
        state?.processingState == ProcessingState.buffering;
    final subtitle = icy ?? item.artist;

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      child: Material(
        color: scheme.surfaceContainerHigh,
        elevation: 6,
        shadowColor: Colors.black54,
        borderRadius: BorderRadius.circular(AppTheme.radiusM),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => Navigator.of(context).push(NowPlayingScreen.route(context)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TrackSwipe(
                onNext: handler.skipToNext,
                onPrevious: handler.skipToPrevious,
                canNext: handler.canSkipNext,
                canPrevious: handler.canSkipPrevious,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 4, 8),
                  child: Row(
                    children: [
                      Artwork(
                        source: item.artUri?.toString(),
                        size: 44,
                        radius: AppTheme.radiusS,
                        icon: item.isStation ? Icons.radio : Icons.music_note,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: AnimatedSwitcher(
                          duration: motion.fast,
                          layoutBuilder: (current, previous) => Stack(
                            alignment: Alignment.centerLeft,
                            children: [...previous, ?current],
                          ),
                          child: Column(
                            key: ValueKey(item.id),
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  if (live) ...[
                                    _LiveBadge(
                                      label: reconnecting
                                          ? 'RECONNECTING'
                                          : busy
                                          ? 'BUFFERING'
                                          : playing
                                          ? 'LIVE'
                                          : 'PAUSED',
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                  if (recording) ...[
                                    const Icon(
                                      Icons.fiber_manual_record,
                                      size: 12,
                                      color: Colors.red,
                                    ),
                                    const SizedBox(width: 2),
                                    Text(
                                      'REC ',
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(color: Colors.red),
                                    ),
                                  ],
                                  if (subtitle != null)
                                    Expanded(
                                      child: Text(
                                        subtitle,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodySmall
                                            ?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                      SizedBox.square(
                        dimension: 48,
                        child: busy
                            ? const Padding(
                                padding: EdgeInsets.all(14),
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : IconButton.filled(
                                tooltip: playing ? 'Pause' : 'Play',
                                icon: Icon(
                                  playing
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                ),
                                onPressed: playing
                                    ? handler.pause
                                    : handler.play,
                              ),
                      ),
                      IconButton(
                        tooltip: live ? 'Next station' : 'Next',
                        icon: const Icon(Icons.skip_next_rounded),
                        onPressed: handler.canSkipNext
                            ? handler.skipToNext
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
              // Ticks repaint only this line, not the card and its shadow.
              const RepaintBoundary(child: _MiniProgress()),
            ],
          ),
        ),
      ),
    );
  }
}

/// The thin progress line. Its own widget so position ticks (several a
/// second) rebuild two pixels, not the whole bar.
class _MiniProgress extends ConsumerWidget {
  const _MiniProgress();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final position = ref.watch(positionProvider).valueOrNull ?? Duration.zero;
    final duration = ref.watch(durationProvider).valueOrNull;
    final scheme = Theme.of(context).colorScheme;
    if (duration == null || duration.inMilliseconds <= 0) {
      return const SizedBox(height: 2);
    }
    final value = (position.inMilliseconds / duration.inMilliseconds).clamp(
      0.0,
      1.0,
    );
    return LinearProgressIndicator(
      value: value,
      minHeight: 2,
      color: scheme.primary,
      backgroundColor: scheme.onSurface.withValues(alpha: 0.08),
    );
  }
}

class _LiveBadge extends StatelessWidget {
  const _LiveBadge({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    final color = label == 'LIVE'
        ? Colors.red
        : Theme.of(context).colorScheme.outline;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: color),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 9,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

/// Shows a snackbar whenever playback fails (bad stream, no network).
class PlaybackErrorListener extends ConsumerWidget {
  const PlaybackErrorListener({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen<AsyncValue<String?>>(playbackErrorProvider, (_, next) {
      final msg = next.valueOrNull;
      if (msg != null) showSnack(context, msg);
    });
    ref.listen<AsyncValue<String>>(playbackNoticeProvider, (_, next) {
      final msg = next.valueOrNull;
      if (msg != null) showSnack(context, msg);
    });
    return child;
  }
}
