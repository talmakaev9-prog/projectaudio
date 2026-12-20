/// Recordings library: play, share, rename (file + entry), delete.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/services/storage_service.dart';
import '../../../core/share/share_content.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/audio/playback_source.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart'
    show audioHandlerProvider, recordingRepositoryProvider;
import '../../files/application/file_ops.dart';
import '../../files/application/file_sync.dart';
import '../../player/presentation/mini_player.dart';
import '../../radio/application/radio_providers.dart'
    show customStationsProvider, favoriteStationsProvider;
import '../application/dvr.dart';

final recordingsProvider = StreamProvider<List<Recording>>(
  (ref) => ref.watch(recordingRepositoryProvider).watchAll(),
);

class RecordingsScreen extends ConsumerWidget {
  const RecordingsScreen({super.key});

  Future<void> _play(WidgetRef ref, Recording r) =>
      ref.read(audioHandlerProvider).setQueue([
        PlaybackSource(
          kind: PlaybackKind.track,
          key: 'track:${r.filePath}',
          uri: r.filePath,
          title: p.basenameWithoutExtension(r.filePath),
          artist: r.stationName,
        ),
      ]);

  Future<void> _rename(BuildContext context, WidgetRef ref, Recording r) async {
    final name = await textInputDialog(
      context,
      title: 'Rename recording',
      initial: p.basenameWithoutExtension(r.filePath),
    );
    if (name == null) return;
    try {
      final changes = await const FileOps().rename(r.filePath, name);
      final newPath = changes[r.filePath];
      if (newPath != null) {
        await ref.read(recordingRepositoryProvider).setFilePath(r.id, newPath);
      }
      await ref.read(fileSyncProvider).apply(changes);
    } on FileOpException catch (e) {
      if (context.mounted) showSnack(context, e.message);
    } on FileSystemException catch (e) {
      if (context.mounted) showSnack(context, 'Rename failed: ${e.message}');
    }
  }

  Future<void> _delete(BuildContext context, WidgetRef ref, Recording r) async {
    final ok = await confirmDialog(
      context,
      title: 'Delete this recording?',
      message: p.basename(r.filePath),
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok) return;
    await ref.read(recordingRepositoryProvider).delete(r.id);
    await ref.read(fileSyncProvider).apply({r.filePath: null}, rescan: false);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final recs = ref.watch(recordingsProvider);
    final dvr = ref.watch(dvrProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Recordings'),
        actions: [
          if (dvr.any((e) => e.finished))
            IconButton(
              tooltip: 'Clear finished timers',
              icon: const Icon(Icons.clear_all),
              onPressed: () => ref.read(dvrProvider.notifier).clearFinished(),
            ),
        ],
      ),
      bottomNavigationBar: const MiniPlayer(),
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'add-timer',
        onPressed: () => Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const AddTimerScreen())),
        icon: const Icon(Icons.alarm_add),
        label: const Text('Add timer'),
      ),
      body: recs.when(
        loading: () => centeredSpinner,
        error: (e, _) => ErrorState(message: '$e'),
        data: (list) {
          if (list.isEmpty && dvr.isEmpty) {
            return const EmptyState(
              icon: Icons.fiber_manual_record_outlined,
              title: 'No recordings yet',
              message:
                  'Tap Record in the live player, "Record this show" in '
                  'a Radiko schedule, or add a timer.',
            );
          }
          final header = Theme.of(context).textTheme.titleSmall
              ?.copyWith(color: Theme.of(context).colorScheme.primary);
          return ListView(
            padding: const EdgeInsets.only(bottom: 88),
            children: [
              if (dvr.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                  child: Text('Scheduled', style: header),
                ),
                for (final e in [
                  ...dvr,
                ]..sort((a, b) => a.startsAt.compareTo(b.startsAt)))
                  _DvrTile(entry: e),
                const Divider(),
              ],
              if (list.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Text('Saved', style: header),
                ),
              for (final r in list) _recordingTile(context, ref, r),
            ],
          );
        },
      ),
    );
  }

  Widget _recordingTile(BuildContext context, WidgetRef ref, Recording r) {
    final started = DateTime.fromMillisecondsSinceEpoch(r.startedMs);
    final exists = File(r.filePath).existsSync();
    return ListTile(
      leading: Icon(
        r.status == 'recording'
            ? Icons.fiber_manual_record
            : Icons.mic_external_on_outlined,
        color: r.status == 'recording' ? Colors.red : null,
      ),
      title: Text(
        p.basenameWithoutExtension(r.filePath),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        [
          '${formatDate(started)} '
              '${TimeOfDay.fromDateTime(started).format(context)}',
          if (formatMs(r.durationMs) != null) formatMs(r.durationMs)!,
          StorageService.humanBytes(r.sizeBytes),
          if (!exists) 'file missing',
        ].join(' · '),
      ),
      enabled: exists,
      onTap: () => _play(ref, r),
      trailing: PopupMenuButton<String>(
        tooltip: 'More',
        onSelected: (v) {
          if (v == 'share') {
            shareWithFeedback(
              context,
              shareRecording(r.filePath, label: r.stationName),
            );
          }
          if (v == 'rename') _rename(context, ref, r);
          if (v == 'delete') _delete(context, ref, r);
        },
        itemBuilder: (_) => [
          if (exists) const PopupMenuItem(value: 'share', child: Text('Share')),
          const PopupMenuItem(value: 'rename', child: Text('Rename')),
          const PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
      ),
    );
  }
}

class _DvrTile extends ConsumerWidget {
  const _DvrTile({required this.entry});
  final DvrEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final e = entry;
    final theme = Theme.of(context);
    String hm(DateTime t) => TimeOfDay.fromDateTime(t).format(context);
    final when = '${formatDate(e.start)} ${hm(e.start)}–${hm(e.end)}';
    final (icon, color, status) = switch (e.status) {
      DvrStatus.scheduled => (
        Icons.alarm,
        theme.colorScheme.primary,
        e.timefree ? 'Saved from the replay after it ends' : 'Records live',
      ),
      DvrStatus.recording => (
        Icons.fiber_manual_record,
        Colors.red,
        'Recording now',
      ),
      DvrStatus.saving => (
        Icons.downloading,
        theme.colorScheme.primary,
        e.progress == null
            ? 'Saving the replay…'
            : 'Saving the replay… ${(e.progress! * 100).round()}%',
      ),
      DvrStatus.done => (Icons.check_circle, Colors.green, 'Saved'),
      DvrStatus.failed => (
        Icons.error_outline,
        theme.colorScheme.error,
        e.message ?? 'Failed',
      ),
    };
    return ListTile(
      leading: Icon(icon, color: color),
      title: Text(
        e.title.isEmpty ? e.stationName : '${e.stationName} · ${e.title}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text('$when\n$status', maxLines: 3),
      isThreeLine: true,
      onTap: e.path == null
          ? null
          : () => ref.read(audioHandlerProvider).setQueue([
              PlaybackSource(
                kind: PlaybackKind.track,
                key: 'track:${e.path}',
                uri: e.path!,
                title: p.basenameWithoutExtension(e.path!),
                artist: e.stationName,
              ),
            ]),
      trailing: IconButton(
        tooltip: e.finished ? 'Remove from list' : 'Cancel',
        icon: Icon(e.finished ? Icons.close : Icons.cancel_outlined),
        onPressed: () => ref.read(dvrProvider.notifier).remove(e.id),
      ),
    );
  }
}

/// Timer for any of your stations (favorites, your own streams, Radiko).
class AddTimerScreen extends ConsumerStatefulWidget {
  const AddTimerScreen({super.key});

  @override
  ConsumerState<AddTimerScreen> createState() => _AddTimerScreenState();
}

class _AddTimerScreenState extends ConsumerState<AddTimerScreen> {
  Station? _station;
  final _title = TextEditingController();
  late DateTime _start = DateTime.now().add(const Duration(minutes: 30));
  Duration _length = const Duration(hours: 1);

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final d = await showDatePicker(
      context: context,
      initialDate: _start,
      firstDate: now,
      lastDate: now.add(const Duration(days: 60)),
    );
    if (d != null) {
      setState(
        () => _start = DateTime(
          d.year,
          d.month,
          d.day,
          _start.hour,
          _start.minute,
        ),
      );
    }
  }

  Future<void> _pickTime() async {
    final t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_start),
    );
    if (t != null) {
      setState(
        () => _start = DateTime(
          _start.year,
          _start.month,
          _start.day,
          t.hour,
          t.minute,
        ),
      );
    }
  }

  Future<void> _save() async {
    final s = _station;
    if (s == null) {
      showSnack(context, 'Pick a station');
      return;
    }
    if (_start.add(_length).isBefore(DateTime.now())) {
      showSnack(context, 'That time is already over');
      return;
    }
    final radiko = s.source == 'radiko';
    await ref
        .read(dvrProvider.notifier)
        .addTimer(
          stationName: s.name,
          title: _title.text.trim(),
          start: _start,
          length: _length,
          streamUrl: radiko ? null : (s.resolvedUrl ?? s.streamUrl),
          radikoStationId: radiko ? s.stationUuid : null,
        );
    if (!mounted) return;
    Navigator.pop(context);
    showSnack(
      context,
      'Timer set. Keep the app running (it can be in the '
      'background) so it can record.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final favs = ref.watch(favoriteStationsProvider).valueOrNull ?? const [];
    final mine = ref.watch(customStationsProvider).valueOrNull ?? const [];
    final stations = {
      for (final s in [...mine, ...favs]) s.id: s,
    }.values.toList();
    const lengths = [15, 30, 45, 60, 90, 120, 180, 240];
    return Scaffold(
      appBar: AppBar(title: const Text('Recording timer')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (stations.isEmpty)
            const Card(
              child: ListTile(
                leading: Icon(Icons.info_outline),
                title: Text('No stations yet'),
                subtitle: Text(
                  'Favorite a station or add your own in Radio → '
                  'My radio first. For Radiko shows, use the calendar in a '
                  'station\'s schedule instead.',
                ),
              ),
            )
          else
            DropdownButtonFormField<int>(
              initialValue: _station?.id,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Station',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final s in stations)
                  DropdownMenuItem(value: s.id, child: Text(s.name)),
              ],
              onChanged: (id) => setState(
                () => _station = stations.where((s) => s.id == id).firstOrNull,
              ),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _title,
            decoration: const InputDecoration(
              labelText: 'Name (optional)',
              hintText: 'e.g. Morning show',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event),
            title: Text(formatDate(_start)),
            trailing: TextButton(
              onPressed: _pickDate,
              child: const Text('Date'),
            ),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.schedule),
            title: Text(
              'Starts ${TimeOfDay.fromDateTime(_start).format(context)}',
            ),
            trailing: TextButton(
              onPressed: _pickTime,
              child: const Text('Time'),
            ),
          ),
          const SizedBox(height: 8),
          Text('Length', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final m in lengths)
                ChoiceChip(
                  label: Text(
                    m < 60
                        ? '$m min'
                        : '${m / 60 % 1 == 0 ? m ~/ 60 : m / 60} h',
                  ),
                  selected: _length.inMinutes == m,
                  onSelected: (_) =>
                      setState(() => _length = Duration(minutes: m)),
                ),
            ],
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: _save,
            icon: const Icon(Icons.alarm_add),
            label: const Text('Set timer'),
          ),
          const SizedBox(height: 8),
          Text(
            'Live timers need the app running (in the background is fine); '
            'a notification keeps it awake from 10 minutes before.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
