/// First launch: choose where downloads / recordings are saved and which
/// folder to scan for existing music. Both can be changed later in Settings.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/permissions.dart';
import '../../core/services/prefs_service.dart';
import '../../core/ui/folder_browser.dart';
import '../../main.dart' show musicScannerProvider, prefsProvider;
import '../music/application/music_providers.dart';
import 'storage_settings.dart';

class SetupScreen extends ConsumerStatefulWidget {
  const SetupScreen({super.key});

  @override
  ConsumerState<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends ConsumerState<SetupScreen> {
  /// null = private app storage.
  String? _storage = '$phoneStorageRoot/Music/ProjectAudio';
  String? _scan = '$phoneStorageRoot/Music';
  bool _saving = false;
  List<StorageVolume> _sdCards = const [];

  @override
  void initState() {
    super.initState();
    storageVolumes().then((v) {
      if (mounted) {
        setState(() => _sdCards = v.where((x) => x.removable).toList());
      }
    });
  }

  Future<void> _pickStorage() async {
    final dir = await pickFolder(
      context,
      title: 'Storage folder',
      initialPath: _storage ?? '$phoneStorageRoot/Music',
      requireWritable: true,
    );
    if (dir != null) setState(() => _storage = dir);
  }

  Future<void> _pickScan() async {
    final dir = await pickFolder(
      context,
      title: 'Folder to scan',
      initialPath: _scan ?? phoneStorageRoot,
    );
    if (dir != null) setState(() => _scan = dir);
  }

  Future<void> _finish() async {
    setState(() => _saving = true);
    await requestAudioPermission();
    var storage = _storage;
    if (storage != null) {
      // SD cards / other folders may need "All files access" (or the app's
      // own folder on the card).
      final ok = await ensureWritable(context, storage);
      if (ok == null) {
        if (mounted) setState(() => _saving = false);
        return;
      }
      storage = ok;
    }
    final settings = ref.read(storageSettingsProvider);
    await settings.setStorageDir(storage);
    final scan = _scan;
    if (scan != null && Directory(scan).existsSync()) {
      await ref.read(musicScannerProvider).addScanRoot(scan);
    }
    // The user chose explicitly: don't add the default device folders.
    await ref
        .read(prefsProvider)
        .setBool(PrefsService.kDeviceFoldersAdded, true);
    await settings.markSetupDone();
    ref.read(scanControllerProvider.notifier).scan();
  }

  String _show(String path) => path.startsWith(phoneStorageRoot)
      ? 'Phone storage${path.substring(phoneStorageRoot.length)}'
      : displayPath(path, _sdCards);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final storage = _storage;
    final scan = _scan;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 32, 20, 24),
          children: [
            Icon(Icons.graphic_eq, size: 56, color: theme.colorScheme.primary),
            const SizedBox(height: 12),
            Text(
              'Welcome to ProjectAudio',
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            Text(
              'Choose two folders. You can change them later in Settings.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 24),
            _Section(
              icon: Icons.save_alt,
              title: '1. Storage folder',
              explanation:
                  'Where YouTube / SoundCloud downloads, podcast '
                  'episodes and radio recordings are saved (in YouTube/, '
                  'SoundCloud/, Podcasts/ and Recordings/ sub-folders).',
              value: storage == null
                  ? 'Private app storage (not visible to other apps)'
                  : _show(storage),
              onChange: _pickStorage,
              suggestions: [
                ('Music/ProjectAudio', '$phoneStorageRoot/Music/ProjectAudio'),
                (
                  'Download/ProjectAudio',
                  '$phoneStorageRoot/Download/ProjectAudio',
                ),
                for (final v in _sdCards)
                  ('${v.label}/Music', '${v.path}/Music/ProjectAudio'),
                ('Private', null),
              ],
              selected: storage,
              onSuggestion: (v) => setState(() => _storage = v),
            ),
            const SizedBox(height: 16),
            _Section(
              icon: Icons.library_music_outlined,
              title: '2. Music folder to scan',
              explanation:
                  'Songs already on your phone or SD card are added '
                  'to the library from here (sub-folders included). More '
                  'folders can be added later in Settings.',
              value: scan == null
                  ? 'Don\'t scan (add folders later)'
                  : _show(scan),
              onChange: _pickScan,
              suggestions: [
                ('Music', '$phoneStorageRoot/Music'),
                ('Download', '$phoneStorageRoot/Download'),
                ('Whole phone', phoneStorageRoot),
                for (final v in _sdCards) (v.label, v.path),
                ('None', null),
              ],
              selected: scan,
              onSuggestion: (v) => setState(() => _scan = v),
            ),
            const SizedBox(height: 28),
            FilledButton.icon(
              onPressed: _saving ? null : _finish,
              icon: _saving
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.arrow_forward),
              label: const Text('Continue'),
            ),
            const SizedBox(height: 8),
            Text(
              'The app asks for access to your audio files so it can scan '
              'and save music.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    required this.icon,
    required this.title,
    required this.explanation,
    required this.value,
    required this.onChange,
    required this.suggestions,
    required this.selected,
    required this.onSuggestion,
  });

  final IconData icon;
  final String title;
  final String explanation;
  final String value;
  final VoidCallback onChange;
  final List<(String, String?)> suggestions;
  final String? selected;
  final ValueChanged<String?> onSuggestion;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Text(title, style: theme.textTheme.titleMedium),
              ],
            ),
            const SizedBox(height: 6),
            Text(explanation, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (label, path) in suggestions)
                  ChoiceChip(
                    label: Text(label),
                    selected: selected == path,
                    onSelected: (_) => onSuggestion(path),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.folder),
              title: Text(value, maxLines: 3),
              trailing: OutlinedButton(
                onPressed: onChange,
                child: const Text('Browse'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
