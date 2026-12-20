/// Find and remove duplicate songs.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/services/storage_service.dart';
import '../../../core/ui/common.dart';
import '../../../data/db/app_database.dart';
import '../../files/application/file_ops.dart';
import '../../files/application/file_sync.dart';
import '../../player/application/player_providers.dart';
import '../../../main.dart' show audioHandlerProvider, trackRepositoryProvider;
import '../application/duplicates.dart';
import '../application/music_providers.dart';

class DuplicatesScreen extends ConsumerStatefulWidget {
  const DuplicatesScreen({super.key});

  @override
  ConsumerState<DuplicatesScreen> createState() => _DuplicatesScreenState();
}

class _DuplicatesScreenState extends ConsumerState<DuplicatesScreen> {
  final Set<DuplicateMode> _modes = {
    DuplicateMode.exactFile,
    DuplicateMode.youtubeId,
    DuplicateMode.metadata,
  };
  List<DuplicateGroup>? _groups;
  final Set<int> _delete = {};
  bool _scanning = false;
  double? _progress;

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _progress = null;
      _groups = null;
      _delete.clear();
    });
    // Refresh the library first: drops entries whose file is gone and
    // entries listing the same file under a second path (/sdcard/…).
    await ref.read(scanControllerProvider.notifier).scan();
    final all = await ref.read(trackRepositoryProvider).getAll();
    final tracks = [
      for (final t in all)
        if (File(t.path).existsSync()) t,
    ];
    if (!mounted) return;
    final groups = await findDuplicates(
      tracks,
      _modes,
      onProgress: (v) {
        if (mounted) setState(() => _progress = v);
      },
    );
    if (!mounted) return;
    setState(() {
      _groups = groups;
      _scanning = false;
      // Pre-select everything except the suggested copy.
      for (final g in groups) {
        for (final t in g.tracks) {
          if (t.id != g.keep.id) _delete.add(t.id);
        }
      }
    });
  }

  List<Track> get _selected => [
    for (final g in _groups ?? const <DuplicateGroup>[])
      for (final t in g.tracks)
        if (_delete.contains(t.id)) t,
  ];

  Future<void> _deleteSelected() async {
    final victims = _selected;
    if (victims.isEmpty) return;
    final bytes = victims.fold<int>(0, (n, t) => n + (t.sizeBytes ?? 0));
    final ok = await confirmDialog(
      context,
      title: 'Delete ${victims.length} file${victims.length == 1 ? '' : 's'}?',
      message:
          'Frees ${StorageService.humanBytes(bytes)}. The files are '
          'removed from your phone and from playlists. This can\'t be undone.',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      final changes = await const FileOps().delete([
        for (final t in victims) t.path,
      ]);
      await ref.read(fileSyncProvider).apply(changes, rescan: false);
      if (!mounted) return;
      showSnack(context, 'Deleted ${victims.length} duplicate(s)');
      await _scan();
    } catch (e) {
      if (mounted) showSnack(context, 'Some files could not be deleted: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = _groups;
    final selected = _selected;
    return Scaffold(
      appBar: AppBar(title: const Text('Find duplicates')),
      bottomNavigationBar: selected.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: theme.colorScheme.error,
                    foregroundColor: theme.colorScheme.onError,
                  ),
                  onPressed: _deleteSelected,
                  icon: const Icon(Icons.delete_outline),
                  label: Text(
                    'Delete ${selected.length} selected '
                    '(${StorageService.humanBytes(selected.fold<int>(0, (n, t) => n + (t.sizeBytes ?? 0)))})',
                  ),
                ),
              ),
            ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text('Match by', style: theme.textTheme.titleSmall),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final m in DuplicateMode.values)
                  FilterChip(
                    label: Text(m.label),
                    selected: _modes.contains(m),
                    onSelected: _scanning
                        ? null
                        : (on) => setState(() {
                            if (on) {
                              _modes.add(m);
                            } else if (_modes.length > 1) {
                              _modes.remove(m);
                            }
                          }),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              'Audio fingerprinting (matching the same song in completely '
              'different files) isn\'t available yet; title + length catches '
              'most re-downloads.',
              style: theme.textTheme.bodySmall,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: FilledButton.tonalIcon(
              onPressed: _scanning ? null : _scan,
              icon: const Icon(Icons.manage_search),
              label: Text(groups == null ? 'Scan library' : 'Scan again'),
            ),
          ),
          if (_scanning)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  LinearProgressIndicator(value: _progress),
                  const SizedBox(height: 6),
                  Text(
                    _progress == null
                        ? 'Comparing…'
                        : 'Checking file contents… ${(_progress! * 100).round()}%',
                  ),
                ],
              ),
            ),
          if (groups != null && groups.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 32),
              child: EmptyState(
                icon: Icons.verified_outlined,
                title: 'No duplicates found',
              ),
            ),
          if (groups != null && groups.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(
                '${groups.length} group${groups.length == 1 ? '' : 's'} · '
                'the best copy of each is kept unless you change it',
                style: theme.textTheme.bodySmall,
              ),
            ),
          for (final g in groups ?? const <DuplicateGroup>[])
            Card(
              margin: const EdgeInsets.fromLTRB(12, 6, 12, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Text(
                      trackTitle(g.keep),
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                    child: Text(
                      g.reasons.map((r) => r.label).join(' · '),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                  for (final t in g.tracks)
                    CheckboxListTile(
                      dense: true,
                      value: _delete.contains(t.id),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          // Never select every copy of a group.
                          final others = g.tracks
                              .where((x) => x.id != t.id)
                              .every((x) => _delete.contains(x.id));
                          if (others) {
                            showSnack(context, 'Keep at least one copy');
                            return;
                          }
                          _delete.add(t.id);
                        } else {
                          _delete.remove(t.id);
                        }
                      }),
                      title: Text(
                        p.basename(t.path),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          if (!_delete.contains(t.id)) 'KEEP',
                          p.basename(p.dirname(t.path)),
                          if (t.sizeBytes != null)
                            StorageService.humanBytes(t.sizeBytes!),
                          if (formatMs(t.durationMs) != null)
                            formatMs(t.durationMs)!,
                          p
                              .extension(t.path)
                              .replaceFirst('.', '')
                              .toUpperCase(),
                        ].join(' · '),
                      ),
                      secondary: IconButton(
                        tooltip: 'Play',
                        icon: const Icon(Icons.play_arrow),
                        onPressed: () => ref
                            .read(audioHandlerProvider)
                            .setQueue([trackSource(t)]),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
