/// Live radio in one panel: the station, what is on air, the transport,
/// volume and the station's actions (record, schedule, favorite, share,
/// sleep timer). Used by the Now Playing screen for Radiko and internet
/// radio alike; on wide screens the on-air panel sits beside the controls.
library;

import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import '../../../core/services/storage_service.dart';
import '../../../core/share/share_content.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/remote/radiko_api.dart';
import '../../../main.dart'
    show audioHandlerProvider, radikoApiProvider, stationRepositoryProvider;
import '../../radio/application/radiko_live.dart';
import '../../radio/application/radio_providers.dart';
import '../../radio/presentation/radiko_schedule_screen.dart';
import '../../recording/application/recorder.dart';
import '../../recording/presentation/recordings_screen.dart';
import '../application/player_providers.dart';
import 'equalizer_screen.dart';
import '../../../core/ui/motion.dart';

class LivePlayerView extends ConsumerWidget {
  const LivePlayerView({
    super.key,
    required this.item,
    required this.onSleepTimer,
    this.sleepEndsAt,
  });

  final MediaItem item;
  final VoidCallback onSleepTimer;
  final DateTime? sleepEndsAt;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(queueItemsProvider).valueOrNull ?? const [];
    final index = queue.indexWhere((q) => q.id == item.id);
    final position = (index >= 0 && queue.length > 1)
        ? 'Station ${index + 1} of ${queue.length}'
        : null;
    final onAir = item.extra('radikoStationId') != null
        ? _RadikoOnAirPanel(item: item)
        : _StreamOnAirPanel(item: item);
    final controls = <Widget>[
      const _Transport(),
      const SizedBox(height: 8),
      const _VolumeRow(),
      const _RecordingBanner(),
      const SizedBox(height: 12),
      _Actions(
        item: item,
        onSleepTimer: onSleepTimer,
        sleepEndsAt: sleepEndsAt,
      ),
    ];

    return LayoutBuilder(
      builder: (context, box) {
        final header = _StationHeader(item: item, position: position);
        if (box.maxWidth >= 720) {
          return SingleChildScrollView(
            physics: const ClampingScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: onAir),
                const SizedBox(width: 24),
                Expanded(
                  child: Column(
                    children: [header, const SizedBox(height: 16), ...controls],
                  ),
                ),
              ],
            ),
          );
        }
        return SingleChildScrollView(
          physics: const ClampingScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                children: [
                  header,
                  const SizedBox(height: 12),
                  onAir,
                  const SizedBox(height: 12),
                  ...controls,
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

int? _stationRowId(MediaItem item) => item.id.startsWith('station:')
    ? int.tryParse(item.id.substring('station:'.length))
    : null;

// ---------------------------------------------------------------- header

class _StationHeader extends StatelessWidget {
  const _StationHeader({required this.item, this.position});
  final MediaItem item;
  final String? position;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final radiko = item.extra('radikoStationId') != null;
    final bitrate = item.extra('bitrate');
    final details =
        (radiko
                ? [
                    'Radiko',
                    if (item.extra('area') != null) item.extra('area')!,
                    if (item.extra('format') != null) item.extra('format')!,
                  ]
                : [
                    if (item.extra('country') != null) item.extra('country')!,
                    if (item.extra('codec') != null)
                      item.extra('codec')!.toUpperCase(),
                    if (bitrate != null && bitrate != '0') '$bitrate kbps',
                  ])
            .where((s) => s.isNotEmpty)
            .join(' · ');

    return Column(
      children: [
        Row(
          children: [
            Artwork(
              source: item.extra('stationLogo') ?? item.artUri?.toString(),
              size: 56,
              radius: 12,
              icon: Icons.radio,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.extra('stationName') ?? item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleLarge,
                  ),
                  if (details.isNotEmpty)
                    Text(
                      details,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
            _FavoriteButton(item: item),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const _LiveStatusPill(),
            const Spacer(),
            if (position != null)
              Text(
                position!,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _FavoriteButton extends ConsumerWidget {
  const _FavoriteButton({required this.item});
  final MediaItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = _stationRowId(item);
    if (id == null) return const SizedBox.shrink();
    final favs = ref.watch(favoriteStationsProvider).valueOrNull;
    final fav = favs?.any((s) => s.id == id) ?? false;
    return IconButton(
      tooltip: fav ? 'Remove from favorites' : 'Add to favorites',
      isSelected: fav,
      icon: const Icon(Icons.star_outline),
      selectedIcon: const Icon(Icons.star, color: Colors.amber),
      onPressed: () => ref.read(stationRepositoryProvider).toggleFavorite(id),
    );
  }
}

/// Connecting / Buffering / Live / Paused / Reconnecting / Error, with
/// Retry after a failed load.
class _LiveStatusPill extends ConsumerWidget {
  const _LiveStatusPill();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(playerStateProvider).valueOrNull;
    final reconnecting = ref.watch(reconnectingProvider).valueOrNull ?? false;
    final error = ref.watch(playbackErrorProvider).valueOrNull;
    final handler = ref.read(audioHandlerProvider);
    final scheme = Theme.of(context).colorScheme;

    final (label, color, icon, showSpinner) = switch (state?.processingState) {
      _ when reconnecting => ('Reconnecting…', Colors.orange, Icons.sync, true),
      ProcessingState.loading => (
        'Connecting…',
        scheme.primary,
        Icons.wifi,
        true,
      ),
      ProcessingState.buffering => (
        'Buffering…',
        scheme.primary,
        Icons.hourglass_top,
        true,
      ),
      ProcessingState.ready when state!.playing => (
        'LIVE',
        Colors.red,
        Icons.circle,
        false,
      ),
      ProcessingState.ready => ('Paused', scheme.outline, Icons.pause, false),
      _ when error != null => (
        'Stream error',
        scheme.error,
        Icons.error_outline,
        false,
      ),
      _ => ('Stopped', scheme.outline, Icons.stop, false),
    };

    final pill = Semantics(
      liveRegion: true,
      label: 'Stream status: $label',
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: color.withValues(alpha: 0.5)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showSpinner)
                SizedBox.square(
                  dimension: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: color,
                  ),
                )
              else
                Icon(icon, size: 12, color: color),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: color,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    final canRetry =
        error != null &&
        state?.processingState != ProcessingState.ready &&
        !reconnecting;
    if (!canRetry) return pill;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        pill,
        const SizedBox(width: 4),
        TextButton.icon(
          onPressed: handler.retryCurrent,
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('Retry'),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- on air

/// The square art with an "ON AIR" / "NOW PLAYING" tag over its corner.
class _TaggedArt extends StatelessWidget {
  const _TaggedArt({
    required this.source,
    required this.tag,
    this.icon = Icons.radio,
  });
  final String? source;
  final String tag;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final size = (box.maxWidth).clamp(120.0, 280.0);
        return Center(
          child: Stack(
            children: [
              Artwork(source: source, size: size, radius: 12, icon: icon),
              Positioned(
                left: 8,
                top: 8,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.red,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(
                    tag,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.6,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
    margin: EdgeInsets.zero,
    elevation: 0,
    color: Theme.of(context).colorScheme.surfaceContainerHigh,
    clipBehavior: Clip.antiAlias,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );
}

/// Radiko: programme art, title, host, time slot with progress, time left
/// and the description (tap to expand).
class _RadikoOnAirPanel extends ConsumerStatefulWidget {
  const _RadikoOnAirPanel({required this.item});
  final MediaItem item;

  @override
  ConsumerState<_RadikoOnAirPanel> createState() => _RadikoOnAirPanelState();
}

class _RadikoOnAirPanelState extends ConsumerState<_RadikoOnAirPanel> {
  Timer? _tick;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    // Moves the time-slot bar along.
    _tick = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  static String _hm(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final onAir = ref.watch(radikoOnAirProvider);
    final api = ref.watch(radikoApiProvider);
    final theme = Theme.of(context);
    final prog = onAir?.programme;
    final stationLogo = widget.item.extra('stationLogo');

    if (prog == null) {
      final loading = onAir == null || onAir.loading;
      return _Panel(
        children: [
          _TaggedArt(source: stationLogo, tag: 'ON AIR'),
          const SizedBox(height: 14),
          Row(
            children: [
              if (loading)
                const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  Icons.info_outline,
                  size: 18,
                  color: theme.colorScheme.outline,
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  loading
                      ? 'Loading the programme…'
                      : onAir.error ?? 'No programme information right now',
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              if (!loading)
                TextButton(
                  onPressed: () =>
                      ref.read(radikoOnAirProvider.notifier).refresh(),
                  child: const Text('Retry'),
                ),
            ],
          ),
        ],
      );
    }

    final now = DateTime.now();
    final progress = onAir!.progressAt(now);
    final endsAt = prog.endsAt;
    final left = endsAt == null
        ? null
        : Duration(milliseconds: endsAt - now.millisecondsSinceEpoch);
    final description = stripHtml(prog.description);

    return _Panel(
      children: [
        _TaggedArt(
          source: api.artworkUrl(prog.image)?.toString() ?? stationLogo,
          tag: 'ON AIR',
          icon: Icons.mic_none,
        ),
        const SizedBox(height: 14),
        Text(
          prog.title,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleMedium,
        ),
        if (prog.performer != null && prog.performer!.isNotEmpty)
          Text(
            prog.performer!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        if (prog.startsAt != null && prog.endsAt != null) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Text(_hm(prog.startsAt!), style: theme.textTheme.bodySmall),
              const SizedBox(width: 8),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 4,
                    semanticsLabel: 'Programme progress',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(_hm(prog.endsAt!), style: theme.textTheme.bodySmall),
            ],
          ),
          if (left != null && !left.isNegative)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                left.inMinutes >= 60
                    ? 'Ends in ${left.inHours} h ${left.inMinutes % 60} min'
                    : 'Ends in ${left.inMinutes} min',
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
        if (description.isNotEmpty) ...[
          const SizedBox(height: 8),
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    description,
                    maxLines: _expanded ? null : 3,
                    overflow: _expanded
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
                  if (description.length > 120)
                    Text(
                      _expanded ? 'Show less' : 'Show more',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Internet radio: station art, the live song title (ICY) when the station
/// sends one.
class _StreamOnAirPanel extends ConsumerWidget {
  const _StreamOnAirPanel({required this.item});
  final MediaItem item;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final icy = ref.watch(icyTitleProvider).valueOrNull;
    final theme = Theme.of(context);
    return _Panel(
      children: [
        _TaggedArt(source: item.artUri?.toString(), tag: 'LIVE'),
        const SizedBox(height: 14),
        Text(
          'NOW PLAYING',
          style: theme.textTheme.labelSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.6,
          ),
        ),
        Text(
          icy ?? 'This station doesn\'t send song titles',
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: icy == null
              ? theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                )
              : theme.textTheme.titleMedium,
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------- controls

class _Transport extends ConsumerWidget {
  const _Transport();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final handler = ref.read(audioHandlerProvider);
    ref.watch(queueItemsProvider); // re-evaluate canSkip* on queue changes
    ref.watch(mediaItemProvider);
    final state = ref.watch(playerStateProvider).valueOrNull;
    final playing = state?.playing ?? false;
    final busy =
        state?.processingState == ProcessingState.loading ||
        state?.processingState == ProcessingState.buffering;

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(
          iconSize: 36,
          tooltip: 'Previous station',
          icon: const Icon(Icons.skip_previous),
          onPressed: handler.canSkipPrevious ? handler.skipToPrevious : null,
        ),
        const SizedBox(width: 20),
        SizedBox.square(
          dimension: 72,
          child: busy
              ? Semantics(
                  label: 'Loading',
                  child: const Padding(
                    padding: EdgeInsets.all(18),
                    child: CircularProgressIndicator(),
                  ),
                )
              : IconButton.filled(
                  iconSize: 40,
                  tooltip: playing ? 'Pause' : 'Play',
                  icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                  onPressed: playing ? handler.pause : handler.play,
                ),
        ),
        const SizedBox(width: 20),
        IconButton(
          iconSize: 36,
          tooltip: 'Next station',
          icon: const Icon(Icons.skip_next),
          onPressed: handler.canSkipNext ? handler.skipToNext : null,
        ),
      ],
    );
  }
}

/// App volume with mute; the device volume keys still work on top.
class _VolumeRow extends ConsumerStatefulWidget {
  const _VolumeRow();

  @override
  ConsumerState<_VolumeRow> createState() => _VolumeRowState();
}

class _VolumeRowState extends ConsumerState<_VolumeRow> {
  double _beforeMute = 1.0;

  @override
  Widget build(BuildContext context) {
    final handler = ref.read(audioHandlerProvider);
    final volume = ref.watch(volumeProvider).valueOrNull ?? handler.volume;
    final muted = volume <= 0.001;
    final pct = (volume * 100).round();
    return Row(
      children: [
        IconButton(
          tooltip: muted ? 'Unmute' : 'Mute',
          icon: Icon(
            muted
                ? Icons.volume_off
                : volume < 0.5
                ? Icons.volume_down
                : Icons.volume_up,
          ),
          onPressed: () {
            if (muted) {
              handler.setVolume(_beforeMute <= 0.001 ? 1.0 : _beforeMute);
            } else {
              _beforeMute = volume;
              handler.setVolume(0);
            }
          },
        ),
        Expanded(
          child: Slider(
            value: volume.clamp(0.0, 1.0),
            label: '$pct%',
            semanticFormatterCallback: (v) => 'Volume ${(v * 100).round()}%',
            onChanged: (v) => handler.setVolume(v, persist: false),
            onChangeEnd: (v) => handler.setVolume(v),
          ),
        ),
        SizedBox(
          width: 44,
          child: Text(
            '$pct%',
            textAlign: TextAlign.end,
            style: Theme.of(context).textTheme.labelMedium,
          ),
        ),
      ],
    );
  }
}

/// Elapsed time and size while the live stream is being recorded.
class _RecordingBanner extends ConsumerStatefulWidget {
  const _RecordingBanner();

  @override
  ConsumerState<_RecordingBanner> createState() => _RecordingBannerState();
}

class _RecordingBannerState extends ConsumerState<_RecordingBanner> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && ref.read(radioRecorderProvider) != null) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rec = ref.watch(radioRecorderProvider);
    if (rec == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final elapsed = DateTime.now().difference(rec.startedAt);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        color: Colors.red.withValues(alpha: 0.08),
        child: ListTile(
          leading: const _BlinkingDot(),
          title: Text(
            'Recording · ${formatDuration(elapsed)} · '
            '${StorageService.humanBytes(rec.bytes)}',
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text(
            rec.error ??
                (rec.reconnecting
                    ? 'Connection dropped — reconnecting…'
                    : rec.path ?? 'Waiting for audio…'),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: rec.error != null
                ? TextStyle(color: theme.colorScheme.error)
                : null,
          ),
        ),
      ),
    );
  }
}

class _BlinkingDot extends StatefulWidget {
  const _BlinkingDot();

  @override
  State<_BlinkingDot> createState() => _BlinkingDotState();
}

class _BlinkingDotState extends State<_BlinkingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
    value: 1,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Animations off: a steady dot instead of a blinking one.
    if (context.motion.enabled) {
      if (!_c.isAnimating) _c.repeat(reverse: true);
    } else {
      _c
        ..stop()
        ..value = 1;
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: Tween(begin: 0.3, end: 1.0).animate(_c),
    child: const Icon(Icons.fiber_manual_record, color: Colors.red),
  );
}

// ---------------------------------------------------------------- actions

class _Actions extends ConsumerWidget {
  const _Actions({
    required this.item,
    required this.onSleepTimer,
    required this.sleepEndsAt,
  });

  final MediaItem item;
  final VoidCallback onSleepTimer;
  final DateTime? sleepEndsAt;

  Future<void> _toggleRecording(BuildContext context, WidgetRef ref) async {
    final recorder = ref.read(radioRecorderProvider.notifier);
    if (ref.read(radioRecorderProvider) == null) {
      final src = ref.read(audioHandlerProvider).current;
      if (src == null) return;
      final show =
          ref.read(radikoOnAirProvider)?.programme?.title ??
          ref.read(icyTitleProvider).valueOrNull;
      await recorder.start(src, show: show);
      return;
    }
    final path = await recorder.stop();
    if (!context.mounted) return;
    showSnack(
      context,
      path == null ? 'Nothing was recorded' : 'Saved to $path',
    );
  }

  Future<void> _openSchedule(BuildContext context, WidgetRef ref) async {
    final id = item.extra('radikoStationId');
    if (id == null) return;
    RadikoStation? station;
    try {
      final list = await ref.read(radikoStationsProvider.future);
      station = list.stations.where((s) => s.id == id).firstOrNull;
    } catch (_) {
      /* offline: fall back to what the player knows */
    }
    if (!context.mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => RadikoScheduleScreen(
          station:
              station ??
              RadikoStation(
                id: id,
                name: item.extra('stationName') ?? item.title,
                logo: item.extra('stationLogo'),
              ),
          available: true,
        ),
      ),
    );
  }

  void _share(BuildContext context, WidgetRef ref) {
    final source = item.extra('source');
    final now =
        ref.read(radikoOnAirProvider)?.programme?.title ??
        ref.read(icyTitleProvider).valueOrNull;
    shareWithFeedback(
      context,
      shareStation(
        name: item.extra('stationName') ?? item.title,
        radikoStationId: item.extra('radikoStationId'),
        homepage: item.extra('homepage'),
        // Custom streams are the user's own addresses: fine to share.
        streamUrl: source == sourceRadiko
            ? null
            : ref.read(audioHandlerProvider).current?.uri,
        nowPlaying: now,
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final recording = ref.watch(radioRecorderProvider) != null;
    final radiko = item.extra('radikoStationId') != null;
    final sleepOn = sleepEndsAt != null;
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 4,
      runSpacing: 8,
      children: [
        _QuickAction(
          icon: recording ? Icons.stop : Icons.fiber_manual_record,
          label: recording ? 'Stop rec.' : 'Record',
          color: Colors.red,
          selected: recording,
          onPressed: () => _toggleRecording(context, ref),
        ),
        if (radiko)
          _QuickAction(
            icon: Icons.calendar_month_outlined,
            label: 'Schedule',
            onPressed: () => _openSchedule(context, ref),
          ),
        _QuickAction(
          icon: sleepOn ? Icons.bedtime : Icons.bedtime_outlined,
          label: sleepOn
              ? TimeOfDay.fromDateTime(sleepEndsAt!).format(context)
              : 'Sleep',
          selected: sleepOn,
          onPressed: onSleepTimer,
        ),
        _QuickAction(
          icon: Icons.equalizer,
          label: 'EQ',
          onPressed: () =>
              Navigator.of(context).push(EqualizerScreen.route()),
        ),
        Builder(
          // Own context so the share sheet anchors on this button.
          builder: (buttonContext) => _QuickAction(
            icon: Icons.share_outlined,
            label: 'Share',
            onPressed: () => _share(buttonContext, ref),
          ),
        ),
        _QuickAction(
          icon: Icons.library_music_outlined,
          label: 'Recordings',
          onPressed: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const RecordingsScreen())),
        ),
      ],
    );
  }
}

/// Labelled round action (icon over a short caption).
class _QuickAction extends StatelessWidget {
  const _QuickAction({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.selected = false,
    this.color,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool selected;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      width: 76,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton.filledTonal(
            tooltip: label,
            isSelected: selected,
            onPressed: onPressed,
            icon: Icon(icon, color: color),
          ),
          const SizedBox(height: 2),
          ExcludeSemantics(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall,
            ),
          ),
        ],
      ),
    );
  }
}
