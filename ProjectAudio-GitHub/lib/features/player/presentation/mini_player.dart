/// Compact player bar shown above the navigation bar while something is
/// loaded. Tap opens the full Now Playing screen.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../../../core/ui/common.dart';
import '../../../main.dart' show audioHandlerProvider;
import '../../recording/application/recorder.dart';
import '../application/player_providers.dart';
import 'now_playing_screen.dart';

class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = ref.watch(mediaItemProvider).valueOrNull;
    if (item == null) return const SizedBox.shrink();

    final handler = ref.read(audioHandlerProvider);
    // Rebuild when the queue changes so Next enables / disables correctly.
    ref.watch(queueItemsProvider);
    final state = ref.watch(playerStateProvider).valueOrNull;
    final position = ref.watch(positionProvider).valueOrNull ?? Duration.zero;
    final duration = ref.watch(durationProvider).valueOrNull;
    final live = item.isLiveRadio;
    final icy = live ? ref.watch(icyTitleProvider).valueOrNull : null;
    final reconnecting =
        live && (ref.watch(reconnectingProvider).valueOrNull ?? false);
    final recording = ref.watch(radioRecorderProvider) != null;
    final scheme = Theme.of(context).colorScheme;

    final playing = state?.playing ?? false;
    final busy =
        state?.processingState == ProcessingState.loading ||
        state?.processingState == ProcessingState.buffering;
    final progress = (duration != null && duration.inMilliseconds > 0)
        ? (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0)
        : null;

    return Material(
      color: scheme.surfaceContainerHigh,
      child: InkWell(
        onTap: () => Navigator.of(context).push(NowPlayingScreen.route()),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (progress != null)
              LinearProgressIndicator(value: progress, minHeight: 2)
            else
              const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 4, 6),
              child: Row(
                children: [
                  Artwork(
                    source: item.artUri?.toString(),
                    size: 44,
                    icon: item.isStation ? Icons.radio : Icons.music_note,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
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
                                style: Theme.of(context).textTheme.labelSmall
                                    ?.copyWith(color: Colors.red),
                              ),
                            ],
                            if ((icy ?? item.artist) != null)
                              Expanded(
                                child: Text(
                                  icy ?? item.artist!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (busy)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox.square(
                        dimension: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else
                    IconButton(
                      tooltip: playing ? 'Pause' : 'Play',
                      icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                      onPressed: playing ? handler.pause : handler.play,
                    ),
                  IconButton(
                    tooltip: live ? 'Next station' : 'Next',
                    icon: const Icon(Icons.skip_next),
                    onPressed: handler.canSkipNext ? handler.skipToNext : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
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
