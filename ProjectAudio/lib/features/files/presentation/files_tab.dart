/// Audio file manager: browse the app's folders and your music folders,
/// search a folder, play / queue / share files, multi-select (long-press,
/// Ctrl/⌘-click; Esc clears, Ctrl/⌘+A selects all), right-click menus,
/// move / copy / rename / new folder, and delete with Undo. Every change
/// is mirrored into the library, podcast downloads and the live play queue.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/constants.dart';
import '../../../core/services/prefs_service.dart';
import '../../../core/services/storage_service.dart';
import '../../../core/services/storage_volumes.dart';
import '../../../core/share/share_content.dart';
import '../../../core/ui/action_menu.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/selection.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../main.dart'
    show audioHandlerProvider, prefsProvider, storageServiceProvider;
import '../../downloads/presentation/downloads_tab.dart';
import '../../music/application/music_providers.dart';
import '../../player/application/player_providers.dart';
import '../../podcasts/application/podcast_providers.dart';
import '../application/file_deletion.dart';
import '../application/file_ops.dart';
import '../application/file_sync.dart';
import 'delete_with_undo.dart';
import '../../../core/ui/motion.dart';

export '../application/file_sync.dart' show fileOpsProvider;

/// A top-level place to browse.
class FileLocation {
  const FileLocation(
    this.label,
    this.path,
    this.icon, {
    this.device = false,
    this.volume = false,
  });
  final String label;
  final String path;
  final IconData icon;
  final bool device;

  /// A whole storage volume (phone storage, SD card, USB drive).
  final bool volume;
}

final fileLocationsProvider = FutureProvider<List<FileLocation>>((ref) async {
  final s = ref.watch(storageServiceProvider);
  final prefs = ref.watch(prefsProvider);
  return [
    FileLocation(
      AppConstants.musicDirName,
      (await s.musicDir()).path,
      Icons.library_music,
    ),
    FileLocation(
      AppConstants.youtubeDirName,
      (await s.youtubeDir()).path,
      Icons.smart_display,
    ),
    FileLocation(
      AppConstants.soundcloudDirName,
      (await s.soundcloudDir()).path,
      Icons.cloud_outlined,
    ),
    FileLocation(
      AppConstants.podcastsDirName,
      (await s.podcastsDir()).path,
      Icons.podcasts,
    ),
    FileLocation(
      AppConstants.recordingsDirName,
      (await s.recordingsDir()).path,
      Icons.fiber_manual_record_outlined,
    ),
    // Files saved before a storage folder was chosen.
    if (s.usesExternalStorage)
      FileLocation(
        'App storage (older files)',
        (await s.root()).path,
        Icons.lock_outline,
      ),
    for (final f in prefs.getStringList(PrefsService.kScanFolders))
      FileLocation(p.basename(f), f, Icons.folder_shared, device: true),
    for (final v in await storageVolumes())
      FileLocation(
        v.label,
        v.path,
        v.removable ? Icons.sd_card : Icons.smartphone,
        device: true,
        volume: true,
      ),
  ];
});

final _sizeProvider = FutureProvider.family<int, String>(
  (ref, path) => ref.watch(storageServiceProvider).dirSize(Directory(path)),
);

class FilesTab extends ConsumerStatefulWidget {
  const FilesTab({super.key, this.active = true});

  /// Whether this tab is the visible one (back button handling).
  final bool active;

  @override
  ConsumerState<FilesTab> createState() => _FilesTabState();
}

class _FilesTabState extends ConsumerState<FilesTab> {
  /// Folder stack; empty = locations list.
  final List<String> _stack = [];
  final _selection = SelectionController<String>();
  final _query = TextEditingController();
  List<FileEntry>? _entries;
  bool _loading = false;
  bool _searching = false;
  FileSort _sort = FileSort.name;
  bool _desc = false;
  bool _audioOnly = true;

  String? get _dir => _stack.isEmpty ? null : _stack.last;
  FileOps get _ops => ref.read(fileOpsProvider);

  /// The folder's entries filtered by the search text.
  List<FileEntry> get _visible {
    final all = _entries ?? const <FileEntry>[];
    final q = _query.text.trim().toLowerCase();
    if (q.isEmpty) return all;
    return [
      for (final e in all)
        if (e.name.toLowerCase().contains(q)) e,
    ];
  }

  Iterable<String> _visiblePaths() => _visible.map((e) => e.path);

  @override
  void dispose() {
    _selection.dispose();
    _query.dispose();
    super.dispose();
  }

  void _closeSearch() {
    _query.clear();
    _searching = false;
  }

  Future<void> _open(String path, {bool device = false}) async {
    if (device) await requestAudioPermission();
    setState(() {
      _stack.add(path);
      _closeSearch();
    });
    _selection.clear();
    await _reload();
  }

  void _up() {
    setState(() {
      _stack.removeLast();
      _entries = null;
      _closeSearch();
    });
    _selection.clear();
    if (_stack.isNotEmpty) _reload();
  }

  Future<void> _reload() async {
    final dir = _dir;
    if (dir == null) {
      ref.invalidate(fileLocationsProvider);
      return;
    }
    setState(() => _loading = true);
    // Leftovers of a delete whose undo window the app didn't survive.
    unawaited(const Trash().purgeStale(dir));
    final list = await _ops.list(
      dir,
      sort: _sort,
      descending: _desc,
      audioOnly: _audioOnly,
    );
    if (!mounted || _dir != dir) return;
    setState(() {
      _entries = list;
      _loading = false;
    });
    _selection.retain(_visiblePaths());
  }

  Future<void> _guard(Future<void> Function() op) async {
    try {
      await op();
    } on FileOpException catch (e) {
      if (mounted) showSnack(context, e.message);
    } on FileSystemException catch (e) {
      if (mounted) showSnack(context, fileErrorMessage(e));
    }
    if (mounted) {
      _selection.clear();
      await _reload();
    }
  }

  // ---------------------------------------------------------------- actions

  List<String> _audioOf(Iterable<String> paths) => [
    for (final path in paths)
      if (!FileSystemEntity.isDirectorySync(path) &&
          AppConstants.isAudioFile(path))
        path,
  ];

  void _play(FileEntry e) {
    final files = _visible.where((x) => x.isAudio).toList();
    final index = files.indexWhere((x) => x.path == e.path);
    ref.read(audioHandlerProvider).setQueue([
      for (final f in files) fileSource(f.path),
    ], index: index < 0 ? 0 : index);
  }

  /// Play / Play next / Add to queue for several files (folders skipped).
  Future<void> _queueFiles(List<String> paths, {required String how}) async {
    final audio = _audioOf(paths);
    if (audio.isEmpty) {
      showSnack(context, 'No audio files selected');
      return;
    }
    final handler = ref.read(audioHandlerProvider);
    final sources = [for (final path in audio) fileSource(path)];
    switch (how) {
      case 'play':
        await handler.setQueue(sources);
      case 'next':
        for (final s in sources.reversed) {
          await handler.playNext(s);
        }
        if (mounted) showSnack(context, 'Playing ${_count(audio.length)} next');
      default:
        for (final s in sources) {
          await handler.enqueue(s);
        }
        if (mounted)
          showSnack(context, 'Added ${_count(audio.length)} to the queue');
    }
    _selection.clear();
  }

  static String _count(int n) => n == 1 ? '1 file' : '$n files';

  void _share(BuildContext anchor, List<String> paths) {
    final files = [
      for (final path in paths)
        if (!FileSystemEntity.isDirectorySync(path)) path,
    ];
    if (files.isEmpty) {
      showSnack(
        context,
        'Folders can\'t be shared. Open one and select its files.',
      );
      return;
    }
    shareWithFeedback(anchor, shareFiles(files));
  }

  Future<void> _rename(FileEntry e) async {
    final (base, _) = e.isDir ? (e.name, '') : _split(e.name);
    final name = await textInputDialog(
      context,
      title: e.isDir ? 'Rename folder' : 'Rename file',
      initial: base,
      hint: e.isDir ? null : 'The extension (${e.ext}) is kept',
    );
    if (name == null) return;
    await _guard(() async {
      final changes = await _ops.rename(e.path, name);
      await ref.read(fileSyncProvider).apply(changes);
    });
  }

  static (String, String) _split(String name) {
    final dot = name.lastIndexOf('.');
    return dot <= 0
        ? (name, '')
        : (name.substring(0, dot), name.substring(dot));
  }

  Future<void> _delete(List<String> paths) => deleteWithUndo(
    context,
    ref,
    paths,
    what: paths.length == 1
        ? '"${p.basename(paths.single)}"'
        : '${paths.length} items',
    onChanged: () {
      if (!mounted) return;
      _selection.clear();
      _reload();
    },
  );

  Future<void> _moveOrCopy(List<String> paths, {required bool move}) async {
    final dest = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => FolderPickerScreen(
          title: move ? 'Move to…' : 'Copy to…',
          actionLabel: move ? 'Move here' : 'Copy here',
        ),
      ),
    );
    if (dest == null) return;
    await _guard(() async {
      final sync = ref.read(fileSyncProvider);
      if (move) {
        await sync.apply(await _ops.move(paths, dest));
      } else {
        await _ops.copy(paths, dest);
        await sync.apply(const {});
      }
      if (mounted) showSnack(context, move ? 'Moved' : 'Copied');
    });
  }

  Future<void> _newFolder() async {
    final dir = _dir;
    if (dir == null) return;
    final name = await textInputDialog(
      context,
      title: 'New folder',
      hint: 'Name',
      confirmLabel: 'Create',
    );
    if (name == null) return;
    await _guard(() async => _ops.createFolder(dir, name));
  }

  void _details(FileEntry e) {
    showDialog<void>(
      context: context,
      animationStyle: context.motion.dialog,
      builder: (ctx) => AlertDialog(
        title: Text(e.name),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!e.isDir) Text('Size: ${StorageService.humanBytes(e.size)}'),
            Text(
              'Modified: ${formatDate(e.modified)} '
              '${TimeOfDay.fromDateTime(e.modified).format(ctx)}',
            ),
            const SizedBox(height: 6),
            SelectableText(e.path),
          ],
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

  /// Follows the shows in an OPML export from another podcast app.
  Future<void> _importOpml(FileEntry e) async {
    showSnack(context, 'Importing podcasts…');
    try {
      final result = await ref
          .read(podcastServiceProvider)
          .importOpml(await File(e.path).readAsString());
      if (mounted) showSnack(context, opmlImportSummary(result));
    } catch (err) {
      if (mounted) showSnack(context, "Couldn't import ${e.name}: $err");
    }
  }

  /// One entry's actions: the ⋮ button and right-click show the same list.
  List<ItemAction> _entryActions(BuildContext anchor, FileEntry e) => [
    if (e.isDir) ItemAction(Icons.folder_open, 'Open', () => _open(e.path)),
    if (e.isAudio) ...[
      ItemAction(Icons.play_arrow, 'Play', () => _play(e)),
      ItemAction(
        Icons.playlist_play,
        'Play next',
        () => _queueFiles([e.path], how: 'next'),
      ),
      ItemAction(
        Icons.queue_music,
        'Add to queue',
        () => _queueFiles([e.path], how: 'queue'),
      ),
    ],
    ItemAction(
      Icons.check_box_outlined,
      'Select',
      () => _selection.toggle(e.path),
    ),
    if (e.ext == '.opml')
      ItemAction(Icons.podcasts, 'Import podcasts', () => _importOpml(e)),
    if (!e.isDir)
      ItemAction(Icons.share_outlined, 'Share', () => _share(anchor, [e.path])),
    ItemAction(Icons.drive_file_rename_outline, 'Rename', () => _rename(e)),
    ItemAction(
      Icons.drive_file_move_outline,
      'Move',
      () => _moveOrCopy([e.path], move: true),
    ),
    ItemAction(Icons.copy, 'Copy', () => _moveOrCopy([e.path], move: false)),
    ItemAction(Icons.info_outline, 'Details', () => _details(e)),
    ItemAction(
      Icons.delete_outline,
      'Delete',
      () => _delete([e.path]),
      destructive: true,
    ),
  ];

  // ---------------------------------------------------------------- UI

  PreferredSizeWidget _selectionBar() {
    final paths = _selection.selected.toList();
    final visible = _visiblePaths();
    final all = _selection.containsAll(visible);
    final single = paths.length == 1
        ? _entries?.where((e) => e.path == paths.single).firstOrNull
        : null;
    return selectionAppBar(
      context: context,
      count: paths.length,
      allSelected: all,
      onClear: _selection.clear,
      onToggleAll: () =>
          all ? _selection.clear() : _selection.selectAll(visible),
      actions: [
        IconButton(
          tooltip: 'Move',
          icon: const Icon(Icons.drive_file_move_outline),
          onPressed: () => _moveOrCopy(paths, move: true),
        ),
        IconButton(
          tooltip: 'Delete',
          icon: const Icon(Icons.delete_outline),
          onPressed: () => _delete(paths),
        ),
        Builder(
          builder: (anchor) => IconButton(
            tooltip: 'More actions',
            icon: const Icon(Icons.more_vert),
            onPressed: () => showActionMenu(anchor, [
              ItemAction(
                Icons.play_arrow,
                'Play',
                () => _queueFiles(paths, how: 'play'),
              ),
              ItemAction(
                Icons.playlist_play,
                'Play next',
                () => _queueFiles(paths, how: 'next'),
              ),
              ItemAction(
                Icons.queue_music,
                'Add to queue',
                () => _queueFiles(paths, how: 'queue'),
              ),
              ItemAction(
                Icons.copy,
                'Copy',
                () => _moveOrCopy(paths, move: false),
              ),
              ItemAction(
                Icons.share_outlined,
                'Share',
                () => _share(anchor, paths),
              ),
              if (single != null)
                ItemAction(
                  Icons.drive_file_rename_outline,
                  'Rename',
                  () => _rename(single),
                ),
            ]),
          ),
        ),
      ],
    );
  }

  PreferredSizeWidget _appBar() {
    if (_selection.active) return _selectionBar();
    final dir = _dir;
    if (dir != null && _searching) {
      return AppBar(
        leading: IconButton(
          tooltip: 'Close search',
          icon: const Icon(Icons.arrow_back),
          onPressed: () => setState(_closeSearch),
        ),
        title: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.escape): () =>
                setState(_closeSearch),
          },
          child: TextField(
            controller: _query,
            autofocus: true,
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Search in ${p.basename(dir)}',
              border: InputBorder.none,
            ),
            onChanged: (_) {
              setState(() {});
              _selection.retain(_visiblePaths());
            },
          ),
        ),
        actions: [
          if (_query.text.isNotEmpty)
            IconButton(
              tooltip: 'Clear search',
              icon: const Icon(Icons.clear),
              onPressed: () => setState(_query.clear),
            ),
        ],
      );
    }
    return AppBar(
      leading: dir == null
          ? null
          : IconButton(
              tooltip: 'Up',
              icon: const Icon(Icons.arrow_back),
              onPressed: _up,
            ),
      title: Text(dir == null ? 'Files' : p.basename(dir)),
      actions: [
        if (dir == null)
          IconButton(
            tooltip: 'Download from YouTube / SoundCloud',
            icon: const Icon(Icons.download_outlined),
            onPressed: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const DownloadsTab())),
          ),
        if (dir != null) ...[
          IconButton(
            tooltip: 'Search in this folder',
            icon: const Icon(Icons.search),
            onPressed: () => setState(() => _searching = true),
          ),
          PopupMenuButton<FileSort>(
            tooltip: 'Sort',
            icon: const Icon(Icons.sort),
            onSelected: (s) {
              setState(() {
                if (s == _sort) {
                  _desc = !_desc;
                } else {
                  _sort = s;
                  _desc = s == FileSort.date || s == FileSort.size;
                }
              });
              _reload();
            },
            itemBuilder: (_) => [
              for (final s in FileSort.values)
                CheckedPopupMenuItem(
                  value: s,
                  checked: s == _sort,
                  child: Text(
                    '${switch (s) {
                      FileSort.name => 'Name',
                      FileSort.date => 'Date',
                      FileSort.size => 'Size',
                      FileSort.type => 'Format',
                    }}${s == _sort ? (_desc ? ' ↓' : ' ↑') : ''}',
                  ),
                ),
            ],
          ),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (v) {
              if (v == 'audio') {
                setState(() => _audioOnly = !_audioOnly);
                _reload();
              } else if (v == 'folder') {
                _newFolder();
              } else if (v == 'select') {
                _selection.selectAll(_visiblePaths());
              }
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                value: 'audio',
                checked: _audioOnly,
                child: const Text('Audio files only'),
              ),
              const PopupMenuItem(value: 'folder', child: Text('New folder')),
              const PopupMenuItem(value: 'select', child: Text('Select all')),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _selection,
      builder: (context, _) {
        final selecting = _selection.active;
        return PopScope(
          canPop:
              !widget.active || (_stack.isEmpty && !selecting && !_searching),
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (selecting) {
              _selection.clear();
            } else if (_searching) {
              setState(_closeSearch);
            } else if (_stack.isNotEmpty) {
              _up();
            }
          },
          child: Scaffold(
            appBar: _appBar(),
            body: _dir == null ? _locations() : _folder(),
          ),
        );
      },
    );
  }

  Widget _locations() {
    final locs = ref.watch(fileLocationsProvider);
    return locs.when(
      loading: () => centeredSpinner,
      error: (e, _) => ErrorState(message: '$e'),
      data: (list) => RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(fileLocationsProvider);
          ref.invalidate(_sizeProvider);
        },
        child: ListView(
          children: [
            const ListTile(dense: true, title: Text('App folders')),
            for (final l in list.where((l) => !l.device)) _locationTile(l),
            if (list.any((l) => l.device && !l.volume)) ...[
              const ListTile(dense: true, title: Text('Music folders')),
              for (final l in list.where((l) => l.device && !l.volume))
                _locationTile(l),
            ],
            if (list.any((l) => l.volume)) ...[
              const ListTile(dense: true, title: Text('Storage')),
              for (final l in list.where((l) => l.volume)) _locationTile(l),
            ],
            const ListTile(
              dense: true,
              leading: Icon(Icons.info_outline),
              title: Text('Add more folders from Music → ⋮ → Music folders.'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _locationTile(FileLocation l) {
    // Measuring a whole phone / SD card would take ages: skip volumes.
    final size = l.volume ? null : ref.watch(_sizeProvider(l.path)).valueOrNull;
    return ListTile(
      leading: Icon(l.icon),
      title: Text(l.label),
      subtitle: Text(
        l.volume
            ? l.path
            : l.device
            ? l.path
            : '${l.label}/',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: size == null ? null : Text(StorageService.humanBytes(size)),
      onTap: () => _open(l.path, device: l.device),
    );
  }

  Widget _folder() {
    final entries = _entries;
    if (_loading && entries == null) return centeredSpinner;
    if (entries == null || entries.isEmpty) {
      return EmptyState(
        icon: Icons.folder_open,
        title: 'Empty folder',
        message: _audioOnly ? 'No audio files or folders here.' : null,
        actionLabel: 'New folder',
        onAction: _newFolder,
      );
    }
    final visible = _visible;
    if (visible.isEmpty) {
      return EmptyState(
        icon: Icons.search_off,
        title: 'Nothing named "${_query.text.trim()}" here',
        actionLabel: 'Clear search',
        onAction: () => setState(_query.clear),
      );
    }
    final current = ref.watch(mediaItemProvider).valueOrNull?.id;
    final selecting = _selection.active;
    final scheme = Theme.of(context).colorScheme;
    return SelectionShortcuts<String>(
      controller: _selection,
      allKeys: _visiblePaths,
      child: RefreshIndicator(
        onRefresh: _reload,
        child: ListView.builder(
          itemCount: visible.length,
          itemBuilder: (_, i) {
            final e = visible[i];
            final selected = _selection.contains(e.path);
            final playing = current == 'track:${e.path}';
            return Builder(
              key: ValueKey(e.path),
              builder: (tile) => ContextMenuRegion(
                onContextMenu: (at) =>
                    showActionMenu(tile, _entryActions(tile, e), at: at),
                child: ListTile(
                  selected: selected,
                  selectedTileColor: scheme.secondaryContainer.withValues(
                    alpha: 0.5,
                  ),
                  leading: selecting
                      ? Checkbox(
                          value: selected,
                          semanticLabel: 'Select ${e.name}',
                          onChanged: (_) => _selection.toggle(e.path),
                        )
                      : Icon(
                          e.isDir
                              ? Icons.folder
                              : e.isAudio
                              ? (playing ? Icons.graphic_eq : Icons.audio_file)
                              : Icons.insert_drive_file_outlined,
                          color: playing ? scheme.primary : null,
                        ),
                  title: Text(
                    e.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: playing
                        ? TextStyle(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          )
                        : null,
                  ),
                  subtitle: Text(
                    e.isDir
                        ? formatDate(e.modified)
                        : '${StorageService.humanBytes(e.size)} · '
                              '${e.ext.replaceFirst('.', '').toUpperCase()} · '
                              '${formatDate(e.modified)}',
                  ),
                  trailing: selecting
                      ? null
                      : Builder(
                          builder: (anchor) => IconButton(
                            tooltip: 'More',
                            icon: const Icon(Icons.more_vert),
                            onPressed: () => showActionMenu(
                              anchor,
                              _entryActions(anchor, e),
                            ),
                          ),
                        ),
                  onTap: () {
                    if (selecting || selectModifierPressed) {
                      _selection.toggle(e.path);
                    } else if (e.isDir) {
                      _open(e.path);
                    } else if (e.isAudio) {
                      _play(e);
                    } else {
                      showActionMenu(tile, _entryActions(tile, e));
                    }
                  },
                  onLongPress: () => _selection.toggle(e.path),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Lets the user pick a destination folder (move / copy).
class FolderPickerScreen extends ConsumerStatefulWidget {
  const FolderPickerScreen({
    super.key,
    required this.title,
    required this.actionLabel,
  });

  final String title;
  final String actionLabel;

  @override
  ConsumerState<FolderPickerScreen> createState() => _FolderPickerScreenState();
}

class _FolderPickerScreenState extends ConsumerState<FolderPickerScreen> {
  String? _dir;
  List<FileEntry> _dirs = const [];

  Future<void> _go(String? dir) async {
    setState(() => _dir = dir);
    if (dir == null) return;
    final list = await ref.read(fileOpsProvider).list(dir, audioOnly: true);
    if (!mounted) return;
    setState(() => _dirs = list.where((e) => e.isDir).toList());
  }

  @override
  Widget build(BuildContext context) {
    final dir = _dir;
    final locs = ref.watch(fileLocationsProvider).valueOrNull ?? const [];
    return Scaffold(
      appBar: AppBar(
        title: Text(dir == null ? widget.title : p.basename(dir)),
        leading: dir == null
            ? null
            : IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () {
                  final isRoot = locs.any((l) => l.path == dir);
                  _go(isRoot ? null : p.dirname(dir));
                },
              ),
      ),
      body: dir == null
          ? ListView(
              children: [
                for (final l in locs)
                  ListTile(
                    leading: Icon(l.icon),
                    title: Text(l.label),
                    onTap: () => _go(l.path),
                  ),
              ],
            )
          : ListView(
              children: [
                for (final d in _dirs)
                  ListTile(
                    leading: const Icon(Icons.folder),
                    title: Text(d.name),
                    onTap: () => _go(d.path),
                  ),
                if (_dirs.isEmpty)
                  const ListTile(title: Text('No sub-folders')),
              ],
            ),
      bottomNavigationBar: dir == null
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                  onPressed: () => Navigator.pop(context, dir),
                  child: Text(widget.actionLabel),
                ),
              ),
            ),
    );
  }
}
