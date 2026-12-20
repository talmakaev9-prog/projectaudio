/// Settings: Radiko proxy (base URL + key + Test connection), downloader
/// engine (yt-dlp version/update, default format, SoundCloud token) and
/// storage usage per folder.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants.dart';
import '../../core/services/prefs_service.dart';
import '../../core/services/storage_service.dart';
import '../../data/remote/radiko_api.dart';
import '../../main.dart'
    show
        prefsProvider,
        radikoApiProvider,
        secureSettingsProvider,
        animationsEnabledProvider,
        storageServiceProvider,
        themeModeProvider;
import '../downloads/presentation/downloads_tab.dart';
import '../../core/services/background_work.dart';
import '../../core/services/permissions.dart';
import '../../core/ui/app_theme.dart';
import '../../core/ui/common.dart';
import '../../core/ui/folder_browser.dart';
import '../music/presentation/music_detail_screens.dart';
import '../player/presentation/equalizer_screen.dart';
import '../setup/storage_settings.dart';
import '../downloads/application/download_queue.dart';
import '../downloads/domain/media_downloader.dart';
import '../../core/ui/motion.dart';

/// yt-dlp version reported by the engine (null when unsupported/unknown).
final ytDlpVersionProvider = FutureProvider<String?>((ref) async {
  final dl = ref.watch(mediaDownloaderProvider);
  if (!dl.isSupported) return null;
  return dl.engineVersion();
});

class SettingsTab extends ConsumerStatefulWidget {
  const SettingsTab({super.key});

  @override
  ConsumerState<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends ConsumerState<SettingsTab> {
  late final TextEditingController _baseUrl;
  late final TextEditingController _proxyKey;
  late final TextEditingController _scToken;
  bool _showKey = false;
  bool _testing = false;
  String? _testResult;
  bool _testFailed = false;
  bool _updating = false;
  Map<String, int>? _sizes;

  @override
  void initState() {
    super.initState();
    final prefs = ref.read(prefsProvider);
    final secrets = ref.read(secureSettingsProvider);
    _baseUrl = TextEditingController(
      text:
          prefs.getString(PrefsService.kRadikoBaseUrl) ??
          AppConstants.radikoProxyBase,
    );
    _proxyKey = TextEditingController(text: secrets.radikoProxyKey);
    _scToken = TextEditingController(text: secrets.soundcloudAuthToken);
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _proxyKey.dispose();
    _scToken.dispose();
    super.dispose();
  }

  void _snack(String msg) =>
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(msg)));

  Future<void> _saveRadiko() async {
    final url = _baseUrl.text.trim();
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      _snack('Base URL must be an https:// address');
      return;
    }
    await ref.read(prefsProvider).setString(PrefsService.kRadikoBaseUrl, url);
    await ref.read(secureSettingsProvider).setRadikoProxyKey(_proxyKey.text);
    if (!mounted) return;
    _snack('Radiko settings saved');
  }

  Future<void> _testConnection() async {
    await _saveRadiko();
    if (!mounted) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final r = await ref.read(radikoApiProvider).testConnection();
      if (!mounted) return;
      final area = r.area.areaName ?? r.area.areaId;
      setState(() {
        _testFailed = !r.health.ok;
        _testResult =
            'Proxy ${r.health.version ?? ''} OK · area $area'
            '${r.area.premium ? ' (Premium)' : ''}';
      });
    } on RadikoApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _testFailed = true;
        _testResult = e.displayMessage;
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _updateYtDlp() async {
    setState(() => _updating = true);
    try {
      final status = await ref.read(mediaDownloaderProvider).updateEngine();
      ref.invalidate(ytDlpVersionProvider);
      if (!mounted) return;
      _snack(
        status == 'ALREADY_UP_TO_DATE'
            ? 'yt-dlp is already up to date'
            : 'yt-dlp updated',
      );
    } on DownloadException catch (e) {
      if (mounted) _snack('${e.displayMessage}: ${e.message}');
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  Future<void> _changeStorage() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      sheetAnimationStyle: context.motion.sheet,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Where should downloads and recordings go?'),
              subtitle: Text(
                'Files already saved stay where they are and '
                'remain in your library.',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: const Text('Choose a folder…'),
              onTap: () => Navigator.pop(ctx, 'pick'),
            ),
            ListTile(
              leading: const Icon(Icons.lock_outline),
              title: const Text('Private app storage'),
              onTap: () => Navigator.pop(ctx, 'private'),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final settings = ref.read(storageSettingsProvider);
    if (choice == 'private') {
      await settings.setStorageDir(null);
    } else {
      final dir = await pickFolder(
        context,
        title: 'Storage folder',
        initialPath: settings.storageDir,
        requireWritable: true,
      );
      if (dir == null) return;
      await settings.setStorageDir(dir);
    }
    if (!mounted) return;
    setState(() => _sizes = null);
    showSnack(context, 'Storage folder updated');
  }

  Future<void> _measureStorage() async {
    final s = ref.read(storageServiceProvider);
    final sizes = <String, int>{
      AppConstants.musicDirName: await s.dirSize(await s.musicDir()),
      AppConstants.podcastsDirName: await s.podcastsSize(),
      AppConstants.recordingsDirName: await s.recordingsSize(),
      AppConstants.youtubeDirName: await s.youtubeSize(),
      AppConstants.soundcloudDirName: await s.soundcloudSize(),
    };
    if (mounted) setState(() => _sizes = sizes);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final version = ref.watch(ytDlpVersionProvider);
    final downloader = ref.watch(mediaDownloaderProvider);
    final prefs = ref.watch(prefsProvider);
    final defaultFormat = AudioFormatChoice.fromName(
      prefs.getString(PrefsService.kYtDefaultFormat),
    );

    Widget header(String text) => SectionHeader(text);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          header('Radiko proxy'),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              children: [
                TextField(
                  controller: _baseUrl,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'Base URL',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _proxyKey,
                  obscureText: !_showKey,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: 'Proxy key',
                    helperText:
                        'Leave empty to use the built-in key. '
                        'Your own key is stored in the device keystore.',
                    helperMaxLines: 2,
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _showKey ? Icons.visibility_off : Icons.visibility,
                      ),
                      onPressed: () => setState(() => _showKey = !_showKey),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    OutlinedButton(
                      onPressed: _saveRadiko,
                      child: const Text('Save'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _testing ? null : _testConnection,
                      child: _testing
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('Test connection'),
                    ),
                  ],
                ),
                if (_testResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      _testResult!,
                      style: TextStyle(
                        color: _testFailed
                            ? theme.colorScheme.error
                            : theme.colorScheme.primary,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          header('YouTube & SoundCloud downloads'),
          FutureBuilder<bool>(
            future: ref
                .read(backgroundWorkProvider)
                .isIgnoringBatteryOptimizations(),
            builder: (context, snap) {
              final ok = snap.data ?? false;
              return ListTile(
                leading: const Icon(Icons.battery_charging_full),
                title: const Text('Background downloads'),
                subtitle: Text(
                  ok
                      ? 'Battery optimization is off for ProjectAudio: long '
                            'playlists keep downloading with the screen off.'
                      : 'Battery optimization can pause long downloads when the '
                            'screen is off. Tap Allow, or set battery use to '
                            '"Unrestricted" in Android settings.',
                ),
                isThreeLine: true,
                onLongPress: () =>
                    ref.read(backgroundWorkProvider).openBatterySettings(),
                trailing: ok
                    ? const Icon(Icons.check_circle, color: Colors.green)
                    : FilledButton.tonal(
                        onPressed: () async {
                          await ref
                              .read(backgroundWorkProvider)
                              .requestIgnoreBatteryOptimizations();
                          // The system dialog returns asynchronously.
                          await Future<void>.delayed(
                            const Duration(seconds: 1),
                          );
                          if (mounted) setState(() {});
                        },
                        child: const Text('Allow'),
                      ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.download_outlined),
            title: const Text('Open downloader'),
            subtitle: const Text(
              'Paste a link, or share one to ProjectAudio '
              'from the YouTube or SoundCloud app',
            ),
            onTap: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const DownloadsTab())),
          ),
          ListTile(
            title: const Text('yt-dlp version'),
            subtitle: Text(switch (version) {
              AsyncData(:final value) =>
                downloader.isSupported
                    ? (value ?? 'Unknown')
                    : 'Not available on this platform',
              AsyncError() => 'Engine not ready',
              _ => 'Checking…',
            }),
            trailing: downloader.isSupported
                ? FilledButton.tonal(
                    onPressed: _updating ? null : _updateYtDlp,
                    child: Text(_updating ? 'Updating…' : 'Update yt-dlp'),
                  )
                : null,
          ),
          ListTile(
            title: const Text('Default YouTube format'),
            trailing: DropdownButton<AudioFormatChoice>(
              value: defaultFormat,
              items: [
                for (final f in AudioFormatChoice.values)
                  DropdownMenuItem(value: f, child: Text(f.label)),
              ],
              onChanged: (f) async {
                if (f == null) return;
                await prefs.setString(PrefsService.kYtDefaultFormat, f.name);
                if (mounted) setState(() {});
              },
            ),
          ),
          _PrefDropdown(
            icon: Icons.speed,
            title: 'Download speed limit',
            subtitle: 'Balanced keeps radio, podcasts and streaming '
                'responsive while downloads run',
            prefKey: PrefsService.kYtRateLimit,
            options: const {
              '': 'Balanced (2 MB/s)',
              'none': 'Unlimited',
              '500K': '500 KB/s',
              '1M': '1 MB/s',
              '5M': '5 MB/s',
            },
          ),
          _PrefDropdown(
            icon: Icons.hourglass_bottom,
            title: 'Pause between playlist videos',
            subtitle: 'Helps avoid YouTube rate limits on big playlists',
            prefKey: PrefsService.kYtItemDelaySeconds,
            options: const {
              '': 'None',
              '5': '5 s',
              '15': '15 s',
              '30': '30 s',
              '60': '1 min',
            },
          ),
          _PrefDropdown(
            icon: Icons.sync,
            title: 'Check synced playlists every',
            prefKey: PrefsService.kPlaylistSyncHours,
            options: const {
              '6': '6 hours',
              '12': '12 hours',
              '': '24 hours',
              '72': '3 days',
              '168': 'Week',
            },
          ),
          ListTile(
            title: const Text('Output folders'),
            subtitle: Text(switch (ref.watch(downloadDirsProvider)) {
              AsyncData(:final value) =>
                'YouTube: ${value.youtube}\nSoundCloud: ${value.soundcloud}',
              _ => 'Loading…',
            }),
            isThreeLine: true,
            onTap: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const DownloadsTab())),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: TextField(
              controller: _scToken,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'SoundCloud OAuth token (optional)',
                helperText: 'Same as scdl --auth-token; needed for your own likes or private sets',
                helperMaxLines: 2,
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.save),
                  onPressed: () async {
                    await ref
                        .read(secureSettingsProvider)
                        .setSoundcloudAuthToken(_scToken.text);
                    ref.invalidate(soundcloudTokenProvider);
                    if (!mounted) return;
                    _snack('SoundCloud token saved');
                  },
                ),
              ),
            ),
          ),
          header('Sound'),
          ListTile(
            leading: const Icon(Icons.equalizer),
            title: const Text('Equalizer'),
            subtitle: const Text(
              'Presets, bands and loudness boost for music, radio and '
              'podcasts',
            ),
            onTap: () => Navigator.of(context).push(EqualizerScreen.route()),
          ),
          header('Appearance'),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SegmentedButton<ThemeMode>(
              segments: const [
                ButtonSegment(
                  value: ThemeMode.system,
                  icon: Icon(Icons.brightness_auto),
                  label: Text('System'),
                ),
                ButtonSegment(
                  value: ThemeMode.light,
                  icon: Icon(Icons.light_mode),
                  label: Text('Light'),
                ),
                ButtonSegment(
                  value: ThemeMode.dark,
                  icon: Icon(Icons.dark_mode),
                  label: Text('Dark'),
                ),
              ],
              selected: {ref.watch(themeModeProvider)},
              onSelectionChanged: (s) async {
                final mode = s.first;
                ref.read(themeModeProvider.notifier).state = mode;
                await prefs.setString(PrefsService.kThemeMode, mode.name);
              },
            ),
          ),
          const SizedBox(height: 8),
          _AnimationsTile(prefs: prefs),
          header('Storage'),
          ListTile(
            leading: const Icon(Icons.save_alt),
            title: const Text('Storage folder'),
            subtitle: Text(
              ref.watch(storageServiceProvider).externalRoot ??
                  'Private app storage',
            ),
            trailing: const Icon(Icons.edit_outlined),
            onTap: _changeStorage,
          ),
          FutureBuilder<bool>(
            future: hasAllFilesAccess(),
            builder: (context, snap) {
              final granted = snap.data ?? false;
              return ListTile(
                leading: const Icon(Icons.sd_card_outlined),
                title: const Text('SD card & all folders'),
                subtitle: Text(
                  granted
                      ? 'All files access is on: the app can save and edit '
                            'files on SD cards and in any folder.'
                      : 'Off: the app can read music everywhere but only save '
                            'in Music, Download and its own SD-card folder.',
                ),
                isThreeLine: true,
                trailing: granted
                    ? const Icon(Icons.check_circle, color: Colors.green)
                    : FilledButton.tonal(
                        onPressed: () async {
                          await requestAllFilesAccess();
                          if (mounted) setState(() {});
                        },
                        child: const Text('Allow'),
                      ),
              );
            },
          ),
          header('Library'),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Music folders'),
            subtitle: const Text('Folders scanned for songs'),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const ScanFoldersScreen()),
            ),
          ),
          header('Folder sizes'),
          if (_sizes == null)
            ListTile(
              title: const Text('Folder sizes'),
              trailing: TextButton(
                onPressed: _measureStorage,
                child: const Text('Calculate'),
              ),
            )
          else
            for (final e in _sizes!.entries)
              ListTile(
                dense: true,
                title: Text('${e.key}/'),
                trailing: Text(StorageService.humanBytes(e.value)),
              ),
          const SizedBox(height: 32),
        ],
      ),
    );
  }
}

/// A ListTile with a dropdown bound to a string preference ('' = default).
class _PrefDropdown extends ConsumerStatefulWidget {
  const _PrefDropdown({
    required this.icon,
    required this.title,
    required this.prefKey,
    required this.options,
    this.subtitle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final String prefKey;
  final Map<String, String> options;

  @override
  ConsumerState<_PrefDropdown> createState() => _PrefDropdownState();
}

class _PrefDropdownState extends ConsumerState<_PrefDropdown> {
  @override
  Widget build(BuildContext context) {
    final prefs = ref.watch(prefsProvider);
    var value = prefs.getString(widget.prefKey) ?? '';
    if (!widget.options.containsKey(value)) value = '';
    return ListTile(
      leading: Icon(widget.icon),
      title: Text(widget.title),
      subtitle: widget.subtitle == null ? null : Text(widget.subtitle!),
      trailing: DropdownButton<String>(
        value: value,
        items: [
          for (final e in widget.options.entries)
            DropdownMenuItem(value: e.key, child: Text(e.value)),
        ],
        onChanged: (v) async {
          if (v == null) return;
          if (v.isEmpty) {
            await prefs.remove(widget.prefKey);
          } else {
            await prefs.setString(widget.prefKey, v);
          }
          if (mounted) setState(() {});
        },
      ),
    );
  }
}

/// Settings → Appearance → Animations. Saved in prefs and applied app-wide
/// through [animationsEnabledProvider] (see core/ui/motion.dart).
class _AnimationsTile extends ConsumerWidget {
  const _AnimationsTile({required this.prefs});
  final PrefsService prefs;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(animationsEnabledProvider);
    final osOff = View.of(
      context,
    ).platformDispatcher.accessibilityFeatures.disableAnimations;
    return SwitchListTile(
      secondary: const Icon(Icons.animation),
      title: const Text('Animations'),
      subtitle: Text(
        osOff
            ? 'Off because "Remove animations" is on in your phone\'s '
                  'accessibility settings'
            : on
            ? 'Transitions, swipes and the player slide'
            : 'Everything changes instantly',
      ),
      value: on && !osOff,
      onChanged: osOff
          ? null
          : (v) async {
              ref.read(animationsEnabledProvider.notifier).state = v;
              await prefs.setBool(PrefsService.kAnimations, v);
            },
    );
  }
}
