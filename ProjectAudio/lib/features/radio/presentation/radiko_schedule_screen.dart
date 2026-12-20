/// A Radiko station's past-week schedule. Past programmes on timefree
/// stations replay on tap; the current one plays live.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/common.dart';
import '../../../data/remote/radiko_api.dart';
import '../../../main.dart' show radikoApiProvider;
import '../../player/presentation/mini_player.dart';
import '../../recording/application/dvr.dart';
import '../application/radio_providers.dart';

class RadikoScheduleScreen extends ConsumerWidget {
  const RadikoScheduleScreen({
    super.key,
    required this.station,
    required this.available,
  });

  final RadikoStation station;
  final bool available;

  static const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  Future<void> _play(
    BuildContext context,
    WidgetRef ref,
    RadikoProgramme prog,
    bool live,
  ) async {
    if (!available) {
      showSnack(context, 'Outside server\'s area (needs Radiko Premium)');
      return;
    }
    try {
      final actions = ref.read(radioActionsProvider);
      if (live) {
        await actions.playRadiko(station, now: prog);
      } else {
        await actions.playTimefree(station, prog);
      }
    } on RadikoApiException catch (e) {
      if (context.mounted) showSnack(context, e.displayMessage);
    } catch (e) {
      if (context.mounted) showSnack(context, 'Could not play: $e');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final schedule = ref.watch(radikoScheduleProvider(station.id));
    final api = ref.watch(radikoApiProvider);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    return Scaffold(
      appBar: AppBar(title: Text(station.name)),
      bottomNavigationBar: const MiniPlayer(),
      body: schedule.when(
        loading: () => centeredSpinner,
        error: (e, _) {
          final err = e is RadikoApiException ? e : null;
          return ErrorState(
            message: err?.displayMessage ?? '$e',
            onRetry: () => ref.invalidate(radikoScheduleProvider(station.id)),
          );
        },
        data: (items) {
          if (items.isEmpty) {
            return const EmptyState(
              icon: Icons.event_busy,
              title: 'No schedule available',
            );
          }
          // Newest day first; inside a day, chronological.
          int dayOf(RadikoProgramme p) {
            final t = DateTime.fromMillisecondsSinceEpoch(p.startsAt ?? 0);
            return t.year * 10000 + t.month * 100 + t.day;
          }

          final sorted = [...items]
            ..sort((a, b) {
              final d = dayOf(b).compareTo(dayOf(a));
              return d != 0 ? d : (a.startsAt ?? 0).compareTo(b.startsAt ?? 0);
            });
          final rows = <Widget>[];
          String? lastDay;
          for (final prog in sorted) {
            final start = prog.startsAt == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(prog.startsAt!);
            final day = start == null
                ? 'Unknown date'
                : '${_weekdays[start.weekday - 1]} ${formatDate(start)}';
            if (day != lastDay) {
              rows.add(
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                  child: Text(
                    day,
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
              );
              lastDay = day;
            }
            final live =
                (prog.startsAt ?? 0) <= nowMs && nowMs < (prog.endsAt ?? 0);
            final past = (prog.endsAt ?? nowMs + 1) <= nowMs;
            final replayable =
                past && station.timefree && prog.ft != null && prog.to != null;
            final time = start == null
                ? ''
                : '${start.hour.toString().padLeft(2, '0')}:'
                      '${start.minute.toString().padLeft(2, '0')}';
            rows.add(
              ListTile(
                // Future shows stay enabled so the Record button works.
                enabled: true,
                leading: Artwork(
                  source: api.artworkUrl(prog.image)?.toString(),
                  size: 48,
                  icon: Icons.mic_none,
                ),
                title: Text(
                  prog.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  [
                    time,
                    if (prog.performer?.isNotEmpty ?? false) prog.performer!,
                  ].where((s) => s.isNotEmpty).join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (live) const Chip(label: Text('LIVE')),
                    if (replayable) const Icon(Icons.play_circle_outline),
                    _DvrButton(station: station, prog: prog, past: past),
                  ],
                ),
                onTap: (live || replayable)
                    ? () => _play(context, ref, prog, live)
                    : null,
              ),
            );
          }
          return ListView(children: rows);
        },
      ),
    );
  }
}

/// "Record show": past (timefree) shows are saved now, live and upcoming
/// ones are scheduled. Shows the DVR state when already set.
class _DvrButton extends ConsumerWidget {
  const _DvrButton({
    required this.station,
    required this.prog,
    required this.past,
  });
  final RadikoStation station;
  final RadikoProgramme prog;
  final bool past;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(dvrProvider);
    final dvr = ref.read(dvrProvider.notifier);
    final entry = dvr.forProgramme(station.id, prog);
    final canSavePast = station.timefree && prog.ft != null && prog.to != null;
    if (past && !canSavePast && entry == null) return const SizedBox.shrink();

    if (entry != null && !entry.finished) {
      final (icon, tip) = switch (entry.status) {
        DvrStatus.saving => (Icons.downloading, 'Saving…'),
        DvrStatus.recording => (Icons.fiber_manual_record, 'Recording'),
        _ => (Icons.alarm_on, 'Scheduled — tap to cancel'),
      };
      return IconButton(
        tooltip: tip,
        icon: Icon(icon, color: Colors.red),
        onPressed: () async {
          final ok = await confirmDialog(
            context,
            title: 'Cancel this recording?',
            message: prog.title,
            confirmLabel: 'Cancel recording',
            destructive: true,
          );
          if (ok) await dvr.remove(entry.id);
        },
      );
    }
    if (entry != null && entry.status == DvrStatus.done) {
      return const Tooltip(
        message: 'Saved to Recordings',
        child: Padding(
          padding: EdgeInsets.all(8),
          child: Icon(Icons.check_circle, color: Colors.green),
        ),
      );
    }
    return IconButton(
      tooltip: past ? 'Save this show' : 'Record this show',
      icon: Icon(past ? Icons.download_outlined : Icons.alarm_add_outlined),
      onPressed: () async {
        final e = await dvr.recordShow(station, prog);
        if (e == null || !context.mounted) return;
        final when = e.timefree
            ? (past
                  ? 'Saving the replay to Recordings…'
                  : 'Will be saved from the replay after it ends')
            : 'Will record live (keep the app running)';
        showSnack(context, '${prog.title}: $when');
      },
    );
  }
}
