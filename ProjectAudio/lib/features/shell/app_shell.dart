/// Navigation shell: Music, Radio, Podcasts, Files, Settings, with the mini
/// player above the bar. The YouTube / SoundCloud downloader opens as a page
/// (from Music or Files, or by sharing a link to the app).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/ui/motion.dart';

import '../../main.dart' show prefsProvider;
import '../downloads/application/download_queue.dart';
import '../downloads/application/engine_upkeep.dart';
import '../downloads/application/playlist_sync.dart';
import '../downloads/application/share_intent.dart';
import '../downloads/presentation/downloads_tab.dart';
import '../files/presentation/files_tab.dart';
import '../music/presentation/music_tab.dart';
import '../player/presentation/mini_player.dart';
import '../podcasts/presentation/podcasts_tab.dart';
import '../radio/application/radiko_live.dart';
import '../recording/application/dvr.dart';
import '../radio/presentation/radio_tab.dart';
import '../settings/settings_tab.dart';

class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  int _index = 0;

  static const filesIndex = 3;

  static const _tabs = [
    (
      icon: Icons.library_music_outlined,
      selected: Icons.library_music,
      label: 'Music',
    ),
    (icon: Icons.radio_outlined, selected: Icons.radio, label: 'Radio'),
    (
      icon: Icons.podcasts_outlined,
      selected: Icons.podcasts,
      label: 'Podcasts',
    ),
    (icon: Icons.folder_outlined, selected: Icons.folder, label: 'Files'),
    (
      icon: Icons.settings_outlined,
      selected: Icons.settings,
      label: 'Settings',
    ),
  ];

  /// Tabs are built the first time they are opened, so Radio and Podcasts
  /// don't hit the network until the user goes there.
  final Set<int> _visited = {0};

  bool _downloaderOpen = false;

  @override
  void initState() {
    super.initState();
    // Follows the Radiko programme on air while a Radiko station plays.
    ref.read(radikoOnAirProvider);
    // Saved YouTube playlists: check for new videos (due ones only).
    ref.read(playlistSyncProvider.notifier).startAutoSync();
    // Scheduled recordings / timefree saves.
    ref.read(dvrProvider.notifier).start();
    // yt-dlp: daily update, weekly "still maintained?" check.
    unawaited(_engineUpkeep());
    // Links shared from YouTube / SoundCloud open the downloader.
    ShareIntentBridge((url) {
      if (!mounted) return;
      ref.read(sharedUrlProvider.notifier).state = url;
    }).start();
    // Android 13+: ask once for notifications. Some phones hide the
    // playback notification and lock-screen player without it.
    if (Platform.isAndroid) unawaited(Permission.notification.request());
  }

  Future<void> _engineUpkeep() async {
    final dl = ref.read(mediaDownloaderProvider);
    if (!dl.isSupported) return;
    final prefs = ref.read(prefsProvider);
    await autoUpdateEngine(dl, prefs);
    if (mounted) ref.invalidate(ytDlpVersionProvider);
    final warning = await checkEngineMaintained(prefs);
    if (warning == null || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber_rounded),
        title: const Text('Downloader may be unmaintained'),
        content: Text(warning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _openDownloader() async {
    if (_downloaderOpen) return; // the open page consumes the link itself
    _downloaderOpen = true;
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const DownloadsTab()));
    _downloaderOpen = false;
  }

  Widget _tab(int i) {
    if (!_visited.contains(i)) return const SizedBox.shrink();
    return switch (i) {
      0 => const MusicTab(),
      1 => const RadioTab(),
      2 => const PodcastsTab(),
      3 => FilesTab(active: _index == filesIndex),
      _ => const SettingsTab(),
    };
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(sharedUrlProvider, (_, url) {
      if (url != null) _openDownloader();
    });

    return PlaybackErrorListener(
      child: Scaffold(
        body: _FadeIndexedStack(
          index: _index,
          children: [for (var i = 0; i < _tabs.length; i++) _tab(i)],
        ),
        bottomNavigationBar: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const MiniPlayer(),
            NavigationBar(
              selectedIndex: _index,
              onDestinationSelected: (i) {
                if (i != _index) HapticFeedback.selectionClick();
                setState(() {
                  _index = i;
                  _visited.add(i);
                });
              },
              destinations: [
                for (final t in _tabs)
                  NavigationDestination(
                    icon: Icon(t.icon),
                    selectedIcon: Icon(t.selected),
                    label: t.label,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// [IndexedStack] (every tab keeps its state and scroll position) with a
/// short fade-in of the tab being switched to. Only opacity animates, so
/// nothing is laid out again; with animations off it is a plain switch.
class _FadeIndexedStack extends StatefulWidget {
  const _FadeIndexedStack({required this.index, required this.children});

  final int index;
  final List<Widget> children;

  @override
  State<_FadeIndexedStack> createState() => _FadeIndexedStackState();
}

class _FadeIndexedStackState extends State<_FadeIndexedStack>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    value: 1,
  );

  @override
  void didUpdateWidget(_FadeIndexedStack old) {
    super.didUpdateWidget(old);
    if (old.index == widget.index) return;
    final motion = MotionScope.read(context);
    if (!motion.enabled) {
      _fade.value = 1;
      return;
    }
    // Short and starting half-visible: the new tab is readable at once and
    // the full-screen opacity layer only lives for 150 ms.
    _fade
      ..duration = motion.fast
      ..forward(from: 0.4);
  }

  @override
  void dispose() {
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: CurvedAnimation(parent: _fade, curve: Curves.easeOut),
    child: IndexedStack(index: widget.index, children: widget.children),
  );
}
