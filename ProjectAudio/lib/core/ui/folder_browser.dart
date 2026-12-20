/// In-app folder browser for picking a directory in phone storage (no SAF
/// dependency is approved). Lists folders only, can create new ones and,
/// when [requireWritable] is set, checks that the app may save audio there.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../services/permissions.dart';
import '../services/storage_volumes.dart';
import 'common.dart';
import 'motion.dart';

export '../services/storage_volumes.dart'
    show phoneStorageRoot, StorageVolume, storageVolumes, displayPath;

/// Opens the browser; returns the chosen absolute path or null.
Future<String?> pickFolder(
  BuildContext context, {
  required String title,
  String? initialPath,
  bool requireWritable = false,
}) async {
  await requestAudioPermission();
  if (!context.mounted) return null;
  return Navigator.of(context).push<String>(
    MaterialPageRoute(
      builder: (_) => FolderBrowserScreen(
        title: title,
        initialPath: initialPath,
        requireWritable: requireWritable,
      ),
    ),
  );
}

/// Can the app create an audio file in [dir]? Creates [dir] if needed.
/// Android only lets apps add files of a matching type to shared folders,
/// so the probe is a tiny `.mp3`.
Future<String?> checkWritable(String dir) async {
  try {
    final d = Directory(dir);
    if (!d.existsSync()) await d.create(recursive: true);
    final probe = File(p.join(dir, '.projectaudio-write-test.mp3'));
    await probe.writeAsBytes(const [0], flush: true);
    await probe.delete();
    return null;
  } on FileSystemException catch (e) {
    return 'Android does not let the app save files here '
        '(${e.osError?.message ?? e.message}). '
        'Pick a folder inside Music or Download.';
  }
}

/// Makes sure the app can save into [dir]. When Android refuses (SD cards,
/// folders outside Music/Download), offers "All files access" or, on an SD
/// card, the app's own folder there. Returns the folder to use, or null.
Future<String?> ensureWritable(BuildContext context, String dir) async {
  if (await checkWritable(dir) == null) return dir;
  final volumes = await storageVolumes();
  final volume = volumeOf(dir, volumes);
  final sd = volume?.removable ?? false;
  if (!context.mounted) return null;
  final choice = await showDialog<String>(
    context: context,
    animationStyle: context.motion.dialog,
    builder: (ctx) => AlertDialog(
      icon: Icon(sd ? Icons.sd_card : Icons.lock_outline),
      title: Text(
        sd
            ? 'Saving to the SD card needs permission'
            : 'Saving here needs permission',
      ),
      content: Text(
        sd
            ? 'Android only lets apps save on an SD card inside their own '
                  'folder. Allow "All files access" to use '
                  '"${displayPath(dir, volumes)}", or use ProjectAudio\'s own '
                  'folder on the SD card (it is deleted if you uninstall the app).'
            : 'Android only lets apps save in Music and Download unless you '
                  'allow "All files access" for ProjectAudio.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Cancel'),
        ),
        if (sd && volume?.appMediaDir != null)
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'app'),
            child: const Text('Use app folder'),
          ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, 'allow'),
          child: const Text('Allow access'),
        ),
      ],
    ),
  );
  if (choice == 'app') {
    final appDir = volume!.appMediaDir!;
    final problem = await checkWritable(appDir);
    if (problem == null) return appDir;
    if (context.mounted) showSnack(context, problem);
    return null;
  }
  if (choice == 'allow') {
    await requestAllFilesAccess();
    final problem = await checkWritable(dir);
    if (problem == null) return dir;
    if (context.mounted) {
      showSnack(
        context,
        'Still not allowed. Turn on "All files access" for ProjectAudio in '
        'Android Settings, then try again.',
      );
    }
  }
  return null;
}

class FolderBrowserScreen extends StatefulWidget {
  const FolderBrowserScreen({
    super.key,
    required this.title,
    this.initialPath,
    this.requireWritable = false,
  });

  final String title;
  final String? initialPath;
  final bool requireWritable;

  @override
  State<FolderBrowserScreen> createState() => _FolderBrowserScreenState();
}

class _FolderBrowserScreenState extends State<FolderBrowserScreen> {
  /// null = list of storage volumes.
  String? _dir;
  List<Directory> _children = const [];
  List<StorageVolume> _volumes = const [];
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final start = widget.initialPath;
    if (start != null && Directory(start).existsSync()) {
      _go(start);
    } else if (Directory(phoneStorageRoot).existsSync()) {
      _go(phoneStorageRoot);
    } else {
      _go(null);
    }
    storageVolumes().then((v) {
      if (mounted) setState(() => _volumes = v);
    });
  }

  bool _isVolume(String path) =>
      _volumes.any((v) => v.path == path) ||
      path == phoneStorageRoot ||
      p.dirname(path) == '/storage';

  void _go(String? dir) {
    if (dir == null) {
      setState(() {
        _dir = null;
        _children = const [];
      });
      return;
    }
    final list = <Directory>[];
    try {
      for (final e in Directory(dir).listSync(followLinks: false)) {
        if (e is Directory && !p.basename(e.path).startsWith('.')) list.add(e);
      }
    } catch (_) {
      /* unreadable folder: show it empty */
    }
    list.sort(
      (a, b) => p
          .basename(a.path)
          .toLowerCase()
          .compareTo(p.basename(b.path).toLowerCase()),
    );
    setState(() {
      _dir = dir;
      _children = list;
    });
  }

  void _up() {
    final dir = _dir;
    if (dir == null) return;
    _go(_isVolume(dir) ? null : p.dirname(dir));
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
    final target = p.join(dir, name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_'));
    try {
      await Directory(target).create(recursive: true);
      _go(target);
    } on FileSystemException catch (e) {
      if (mounted) showSnack(context, 'Could not create folder: ${e.message}');
    }
  }

  Future<void> _choose() async {
    final dir = _dir;
    if (dir == null) return;
    var chosen = dir;
    if (widget.requireWritable) {
      setState(() => _busy = true);
      final ok = await ensureWritable(context, dir);
      if (!mounted) return;
      setState(() => _busy = false);
      if (ok == null) return;
      chosen = ok;
    }
    if (mounted) Navigator.pop(context, chosen);
  }

  String _label(String path) {
    for (final v in _volumes) {
      if (v.path == path) return v.label;
    }
    if (path == phoneStorageRoot) return 'Phone storage';
    if (p.dirname(path) == '/storage')
      return 'SD card / USB (${p.basename(path)})';
    return p.basename(path);
  }

  @override
  Widget build(BuildContext context) {
    final dir = _dir;
    return PopScope(
      canPop: dir == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _up();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.title),
          actions: [
            if (dir != null)
              IconButton(
                tooltip: 'New folder',
                icon: const Icon(Icons.create_new_folder_outlined),
                onPressed: _newFolder,
              ),
          ],
        ),
        body: Column(
          children: [
            if (dir != null)
              Material(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: ListTile(
                  dense: true,
                  leading: IconButton(
                    tooltip: 'Up',
                    icon: const Icon(Icons.arrow_upward),
                    onPressed: _up,
                  ),
                  title: Text(
                    displayPath(dir, _volumes),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            Expanded(
              child: dir == null
                  ? ListView(
                      children: [
                        for (final v in _volumes)
                          ListTile(
                            leading: Icon(
                              v.removable ? Icons.sd_card : Icons.smartphone,
                            ),
                            title: Text(v.label),
                            subtitle: Text(v.path),
                            onTap: () => _go(v.path),
                          ),
                        if (_volumes.isEmpty)
                          const ListTile(
                            title: Text('No storage found on this device'),
                          ),
                      ],
                    )
                  : _children.isEmpty
                  ? const EmptyState(
                      icon: Icons.folder_open,
                      title: 'No sub-folders',
                      message: 'Use this folder, or create a new one.',
                    )
                  : ListView.builder(
                      itemCount: _children.length,
                      itemBuilder: (_, i) => ListTile(
                        leading: const Icon(Icons.folder),
                        title: Text(p.basename(_children[i].path)),
                        onTap: () => _go(_children[i].path),
                      ),
                    ),
            ),
          ],
        ),
        bottomNavigationBar: dir == null
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _choose,
                    icon: _busy
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.check),
                    label: Text('Use "${_label(dir)}"'),
                  ),
                ),
              ),
      ),
    );
  }
}
