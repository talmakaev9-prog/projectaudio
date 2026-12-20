/// Downloader page (opened from Music / Files or by sharing a link):
/// paste or share a YouTube / SoundCloud link, inspect it, pick a
/// format (YouTube) or scdl-style options (SoundCloud) and queue it.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/prefs_service.dart';
import '../../../core/services/storage_service.dart';
import '../../../main.dart' show prefsProvider;
import '../application/download_queue.dart';
import '../application/share_intent.dart';
import '../domain/media_downloader.dart';
import '../domain/ytdlp_args.dart';
import '../../../core/ui/folder_browser.dart';
import '../../setup/storage_settings.dart';
import '../application/playlist_sync.dart';
import 'background_prompt.dart';
import '../../../core/ui/motion.dart';

class DownloadsTab extends ConsumerStatefulWidget {
  const DownloadsTab({super.key});

  @override
  ConsumerState<DownloadsTab> createState() => _DownloadsTabState();
}

class _DownloadsTabState extends ConsumerState<DownloadsTab> {
  final _url = TextEditingController();

  MediaInfo? _info;
  DownloadException? _infoError;
  bool _loadingInfo = false;

  AudioFormatChoice _format = AudioFormatChoice.best;
  String? _formatId;
  bool _wholePlaylist = false;
  bool _keepInSync = false;
  SoundCloudOptions _sc = const SoundCloudOptions();

  @override
  void initState() {
    super.initState();
    final prefs = ref.read(prefsProvider);
    _format = AudioFormatChoice.fromName(
      prefs.getString(PrefsService.kYtDefaultFormat),
    );
    _url.addListener(() => setState(() {}));
    // Opened from a share: take the link that is waiting.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final shared = ref.read(sharedUrlProvider);
      if (shared == null) return;
      ref.read(sharedUrlProvider.notifier).state = null;
      _url.text = shared;
      _fetchInfo();
    });
  }

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  MediaSite get _site => detectSite(_url.text);

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final url = extractFirstUrl(data?.text ?? '');
    if (url == null) {
      _snack('Clipboard has no link');
      return;
    }
    _url.text = url;
    await _fetchInfo();
  }

  Future<void> _fetchInfo() async {
    final url = _url.text.trim();
    if (url.isEmpty) return;
    setState(() {
      _loadingInfo = true;
      _info = null;
      _infoError = null;
      _formatId = null;
      _wholePlaylist = false;
    });
    try {
      final info = await ref.read(mediaInfoServiceProvider).fetch(url);
      if (!mounted) return;
      setState(() {
        _info = info;
        // A playlist link means the playlist unless the user says otherwise.
        if (info.isPlaylist) _wholePlaylist = true;
      });
    } on DownloadException catch (e) {
      if (!mounted) return;
      setState(() => _infoError = e);
    } finally {
      if (mounted) setState(() => _loadingInfo = false);
    }
  }

  Future<void> _enqueue() async {
    final url = _url.text.trim();
    if (_site == MediaSite.other) {
      _snack('Only YouTube and SoundCloud links are supported');
      return;
    }
    final whole = _wholePlaylist || _isPlaylistOnlyUrl(url);
    final bigJob =
        whole ||
        (_info?.isPlaylist ?? false) ||
        (_site == MediaSite.soundcloud && YtDlpArgs.isSoundCloudProfile(url));
    final title = _info?.title ?? url;
    String? syncId;
    if (whole && _site == MediaSite.youtube && _keepInSync) {
      syncId = await ref
          .read(playlistSyncProvider.notifier)
          .add(url: url, title: title, format: _format);
    }
    ref
        .read(downloadQueueProvider.notifier)
        .enqueue(
          url: url,
          title: title,
          thumbnailUrl: _info?.thumbnailUrl,
          format: _format,
          formatId: _info?.isPlaylist == true ? null : _formatId,
          wholePlaylist: whole,
          scOptions: _sc,
          syncId: syncId,
        );
    if (!mounted) return;
    _snack(syncId == null ? 'Added to queue' : 'Added and saved for syncing');
    // Long jobs: make sure Android lets them finish in the background.
    await prepareBackgroundDownloads(context, ref, bigJob: bigJob);
  }

  /// `youtube.com/playlist?list=…` has no single video to fall back to.
  static bool _isPlaylistOnlyUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.path.contains('/playlist') &&
        uri.queryParameters.containsKey('list');
  }

  void _snack(String msg) =>
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(msg)));

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(sharedUrlProvider, (_, url) {
      if (url == null) return;
      _url.text = url;
      ref.read(sharedUrlProvider.notifier).state = null;
      _fetchInfo();
    });

    final downloader = ref.watch(mediaDownloaderProvider);
    final jobs = ref.watch(downloadQueueProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Downloads'),
        actions: [
          if (jobs.any(
            (j) =>
                j.status == JobStatus.running || j.status == JobStatus.queued,
          ))
            IconButton(
              tooltip: 'Pause all',
              icon: const Icon(Icons.pause_circle_outline),
              onPressed: () =>
                  ref.read(downloadQueueProvider.notifier).pauseAll(),
            )
          else if (jobs.any((j) => j.status == JobStatus.paused))
            IconButton(
              tooltip: 'Resume all',
              icon: const Icon(Icons.play_circle_outline),
              onPressed: () =>
                  ref.read(downloadQueueProvider.notifier).resumeAll(),
            ),
          if (jobs.any((j) => j.isFinished))
            IconButton(
              tooltip: 'Clear finished',
              icon: const Icon(Icons.clear_all),
              onPressed: () =>
                  ref.read(downloadQueueProvider.notifier).clearFinished(),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (!downloader.isSupported)
            const Card(
              child: ListTile(
                leading: Icon(Icons.info_outline),
                title: Text('Not available on this platform yet'),
                subtitle: Text(
                  'YouTube and SoundCloud downloads use a bundled yt-dlp '
                  'engine that currently ships on Android only.',
                ),
              ),
            ),
          const _OutputFolderCard(),
          const SizedBox(height: 12),
          _urlField(),
          const SizedBox(height: 12),
          if (_loadingInfo) const LinearProgressIndicator(),
          if (_infoError != null) _errorCard(_infoError!),
          if (_info != null) _infoCard(_info!),
          if (_info?.previewOnly ?? false)
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: const ListTile(
                leading: Icon(Icons.lock_outline),
                title: Text('SoundCloud Go+ track'),
                subtitle: Text(
                  'Only a 30-second preview is available, so it can\'t be '
                  'downloaded. A Go+ account token in Settings unlocks it.',
                ),
              ),
            ),
          if (_url.text.trim().isNotEmpty && _site == MediaSite.youtube)
            _youtubeOptions(),
          if (_url.text.trim().isNotEmpty && _site == MediaSite.soundcloud)
            _soundcloudOptions(),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed:
                downloader.isSupported &&
                    _url.text.trim().isNotEmpty &&
                    _site != MediaSite.other &&
                    !(_info?.previewOnly ?? false)
                ? _enqueue
                : null,
            icon: const Icon(Icons.download),
            label: const Text('Download'),
          ),
          const SizedBox(height: 24),
          const _SyncedPlaylistsSection(),
          if (jobs.isNotEmpty)
            Text('Queue', style: Theme.of(context).textTheme.titleMedium),
          for (final job in jobs.reversed) _JobTile(job: job),
        ],
      ),
    );
  }

  Widget _urlField() => TextField(
    controller: _url,
    keyboardType: TextInputType.url,
    decoration: InputDecoration(
      labelText: 'YouTube or SoundCloud link',
      border: const OutlineInputBorder(),
      suffixIcon: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Paste',
            icon: const Icon(Icons.content_paste),
            onPressed: _paste,
          ),
          IconButton(
            tooltip: 'Fetch info',
            icon: const Icon(Icons.search),
            onPressed: _loadingInfo ? null : _fetchInfo,
          ),
        ],
      ),
    ),
    onSubmitted: (_) => _fetchInfo(),
  );

  Widget _errorCard(DownloadException e) => Card(
    color: Theme.of(context).colorScheme.errorContainer,
    child: ListTile(
      leading: const Icon(Icons.error_outline),
      title: Text(e.displayMessage),
      subtitle: e.message.isEmpty ? null : Text(e.message, maxLines: 3),
      trailing: e.retryable
          ? IconButton(icon: const Icon(Icons.refresh), onPressed: _fetchInfo)
          : null,
    ),
  );

  Widget _infoCard(MediaInfo info) {
    final subtitle = <String>[
      if (info.uploader != null) info.uploader!,
      if (info.duration != null) StorageService.humanDuration(info.duration!),
      if (info.isPlaylist)
        'Playlist · ${info.entryCount ?? '?'}'
            '${(info.entryCount ?? 0) >= 100 ? '+' : ''} items',
    ].join(' · ');
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            leading: info.thumbnailUrl == null
                ? const Icon(Icons.audiotrack)
                : ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: Image.network(
                      info.thumbnailUrl!,
                      width: 56,
                      height: 56,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const Icon(Icons.audiotrack),
                    ),
                  ),
            title: Text(info.title, maxLines: 2),
            subtitle: subtitle.isEmpty ? null : Text(subtitle),
          ),
          if (info.audioFormats.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: DropdownButtonFormField<String?>(
                key: ValueKey('fmt-${info.id}'),
                initialValue: _formatId,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Source stream',
                  border: OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem(
                    value: null,
                    child: Text('Automatic (best match)'),
                  ),
                  for (final f in info.audioFormats)
                    DropdownMenuItem(
                      value: f.formatId,
                      child: Text(
                        f.sizeBytes == null
                            ? f.label
                            : '${f.label} · ${StorageService.humanBytes(f.sizeBytes!)}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) => setState(() => _formatId = v),
              ),
            ),
        ],
      ),
    );
  }

  Widget _youtubeOptions() {
    final uri = Uri.tryParse(_url.text.trim());
    final hasList = uri?.queryParameters.containsKey('list') ?? false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        Text('Format', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          children: [
            for (final f in AudioFormatChoice.values)
              ChoiceChip(
                label: Text(f.label),
                selected: _format == f,
                onSelected: (_) => setState(() => _format = f),
              ),
          ],
        ),
        if ((hasList || (_info?.isPlaylist ?? false)) &&
            !_isPlaylistOnlyUrl(_url.text.trim()))
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Download the whole playlist'),
            subtitle: const Text('Off = only the video in the link'),
            value: _wholePlaylist,
            onChanged: (v) => setState(() => _wholePlaylist = v),
          ),
        if (_wholePlaylist || _isPlaylistOnlyUrl(_url.text.trim()))
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Keep this playlist in sync'),
            subtitle: const Text(
              'Checks for new uploads automatically and downloads only '
              'what\'s missing',
            ),
            value: _keepInSync,
            onChanged: (v) => setState(() => _keepInSync = v),
          ),
      ],
    );
  }

  Widget _soundcloudOptions() {
    final isProfile = YtDlpArgs.isSoundCloudProfile(_url.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (isProfile) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<SoundCloudScope>(
            initialValue: _sc.scope,
            decoration: const InputDecoration(
              labelText: 'From this profile',
              border: OutlineInputBorder(),
            ),
            items: [
              for (final s in SoundCloudScope.values)
                DropdownMenuItem(value: s, child: Text(s.label)),
            ],
            onChanged: (v) =>
                setState(() => _sc = _sc.copyWith(scope: v ?? _sc.scope)),
          ),
        ],
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Only new tracks'),
          subtitle: const Text('Skip anything downloaded before'),
          value: _sc.onlyNew,
          onChanged: (v) => setState(() => _sc = _sc.copyWith(onlyNew: v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Playlist as album tags'),
          value: _sc.albumTags,
          onChanged: (v) => setState(() => _sc = _sc.copyWith(albumTags: v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Artist from "Artist - Title"'),
          value: _sc.artistFromTitle,
          onChanged: (v) =>
              setState(() => _sc = _sc.copyWith(artistFromTitle: v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Allow Opus streams'),
          value: _sc.preferOpus,
          onChanged: (v) => setState(() => _sc = _sc.copyWith(preferOpus: v)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('MP3 only'),
          value: _sc.onlyMp3,
          onChanged: (v) => setState(() => _sc = _sc.copyWith(onlyMp3: v)),
        ),
      ],
    );
  }
}

class _OutputFolderCard extends ConsumerWidget {
  const _OutputFolderCard();

  Future<void> _change(BuildContext context, WidgetRef ref) async {
    final settings = ref.read(storageSettingsProvider);
    final current = ref.read(downloadDirsProvider).valueOrNull?.youtube;
    final choice = await showModalBottomSheet<String>(
      context: context,
      sheetAnimationStyle: context.motion.sheet,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: const Text('Choose a folder for YouTube downloads…'),
              onTap: () => Navigator.pop(ctx, 'pick'),
            ),
            if (settings.youtubeOverride != null)
              ListTile(
                leading: const Icon(Icons.restart_alt),
                title: const Text('Use the default (Storage folder/YouTube)'),
                onTap: () => Navigator.pop(ctx, 'reset'),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !context.mounted) return;
    if (choice == 'reset') {
      await settings.setYoutubeDir(null);
      return;
    }
    final dir = await pickFolder(
      context,
      title: 'YouTube download folder',
      initialPath: current,
      requireWritable: true,
    );
    if (dir != null) await settings.setYoutubeDir(dir);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dirs = ref.watch(downloadDirsProvider).valueOrNull;
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Icon(Icons.folder_outlined, color: theme.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Saving to', style: theme.textTheme.labelMedium),
                  SelectableText(
                    dirs == null ? '…' : 'YouTube: ${dirs.youtube}',
                    style: theme.textTheme.bodySmall,
                  ),
                  if (dirs != null)
                    SelectableText(
                      'SoundCloud: ${dirs.soundcloud}',
                      style: theme.textTheme.bodySmall,
                    ),
                ],
              ),
            ),
            TextButton(
              onPressed: () => _change(context, ref),
              child: const Text('Change'),
            ),
          ],
        ),
      ),
    );
  }
}

class _JobTile extends ConsumerWidget {
  const _JobTile({required this.job});
  final DownloadJob job;

  String _itemLabel() {
    final unit = job.site == MediaSite.soundcloud ? 'Track' : 'Video';
    if (job.itemIndex != null && job.itemCount != null) {
      return '$unit ${job.itemIndex} of ${job.itemCount}';
    }
    return job.stage ?? 'Starting';
  }

  String _telemetry() => [
    if (job.itemPercent != null) '${job.itemPercent!.toStringAsFixed(1)}%',
    if (job.totalSize != null) job.totalSize!,
    if (job.speed != null) job.speed!,
    if (job.eta != null) '${StorageService.humanDuration(job.eta!)} left',
  ].join(' · ');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.read(downloadQueueProvider.notifier);
    final theme = Theme.of(context);
    final saved = job.count(ItemOutcome.saved);
    final failed = job.count(ItemOutcome.failed);
    final skipped = job.count(ItemOutcome.skipped);
    final problems = job.items
        .where((i) => i.outcome != ItemOutcome.saved)
        .toList();

    final status = switch (job.status) {
      JobStatus.queued => 'Queued',
      JobStatus.running => _itemLabel(),
      JobStatus.paused => [
        'Paused',
        if (saved > 0) '$saved saved so far',
        if (job.itemIndex != null && job.itemCount != null)
          'stopped at ${job.itemIndex} of ${job.itemCount}',
      ].join(' · '),
      JobStatus.completed => [
        job.error == null ? 'Done' : 'Done with errors',
        '${job.files.length} file${job.files.length == 1 ? '' : 's'} saved',
        if (failed > 0) '$failed failed',
        if (skipped > 0) '$skipped skipped',
        if (job.skippedPreviewOnly > 0)
          '${job.skippedPreviewOnly} Go+ track${job.skippedPreviewOnly == 1 ? '' : 's'} skipped (preview only)',
      ].join(' · '),
      JobStatus.failed =>
        job.error == null
            ? 'Failed'
            : '${job.error!.displayMessage}: ${job.error!.message}',
      JobStatus.cancelled => [
        'Cancelled',
        if (saved > 0) '$saved saved before cancelling',
      ].join(' · '),
    };

    return Card(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8, top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: Icon(
                job.site == MediaSite.soundcloud
                    ? Icons.cloud
                    : Icons.smart_display,
              ),
              title: Text(job.title, maxLines: 2),
              subtitle: Text(
                status,
                maxLines: 4,
                style: job.status == JobStatus.failed
                    ? TextStyle(color: theme.colorScheme.error)
                    : null,
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (job.status == JobStatus.queued ||
                      job.status == JobStatus.running)
                    IconButton(
                      tooltip: 'Pause',
                      icon: const Icon(Icons.pause),
                      onPressed: () => queue.pause(job.id),
                    ),
                  if (job.status == JobStatus.paused)
                    IconButton(
                      tooltip: 'Resume',
                      icon: const Icon(Icons.play_arrow),
                      onPressed: () => queue.resume(job.id),
                    ),
                  if (job.status == JobStatus.queued ||
                      job.status == JobStatus.running ||
                      job.status == JobStatus.paused)
                    IconButton(
                      tooltip: 'Cancel',
                      icon: const Icon(Icons.close),
                      onPressed: () => queue.cancel(job.id),
                    ),
                  if ((job.status == JobStatus.failed ||
                          job.status == JobStatus.cancelled) &&
                      (job.error?.retryable ?? true))
                    IconButton(
                      tooltip: 'Retry',
                      icon: const Icon(Icons.refresh),
                      onPressed: () => queue.retry(job.id),
                    ),
                  if (job.isFinished)
                    IconButton(
                      tooltip: 'Remove',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => queue.remove(job.id),
                    ),
                ],
              ),
            ),
            if (job.status == JobStatus.running)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (job.itemCount != null) ...[
                      Text(
                        'Overall ${job.percent?.toStringAsFixed(0) ?? 0}%'
                        '${saved + failed + skipped > 0 ? ' · $saved saved · $failed failed · $skipped skipped' : ''}',
                        style: theme.textTheme.labelSmall,
                      ),
                      const SizedBox(height: 4),
                      LinearProgressIndicator(
                        value: job.percent == null ? null : job.percent! / 100,
                      ),
                      const SizedBox(height: 10),
                    ],
                    if (job.itemTitle != null)
                      Text(
                        job.itemTitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium,
                      ),
                    Text(
                      [
                        if (job.stage != null) job.stage!,
                        if (_telemetry().isNotEmpty) _telemetry(),
                      ].join(' · '),
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value: job.itemPercent == null
                          ? null
                          : job.itemPercent! / 100,
                      minHeight: 3,
                    ),
                  ],
                ),
              ),
            if (job.outputDir != null && job.status != JobStatus.queued)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SelectableText(
                  '→ ${job.outputDir}',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            if (job.isFinished && job.retryableCount > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    queue.retryFailed(job.id);
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      SnackBar(
                        content: Text(
                          'Retrying ${job.retryableCount} video(s)',
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.replay),
                  label: Text('Retry failed (${job.retryableCount})'),
                ),
              ),
            if (problems.isNotEmpty)
              ExpansionTile(
                title: Text(
                  '${problems.length} item${problems.length == 1 ? '' : 's'} '
                  'not saved',
                  style: theme.textTheme.labelLarge,
                ),
                children: [
                  for (final it in problems.take(200))
                    ListTile(
                      dense: true,
                      leading: Icon(
                        it.outcome == ItemOutcome.failed
                            ? Icons.error_outline
                            : Icons.skip_next,
                        color: it.outcome == ItemOutcome.failed
                            ? theme.colorScheme.error
                            : null,
                      ),
                      title: Text(
                        '${it.index}. ${it.title}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: it.message == null
                          ? null
                          : SelectableText(it.message!, maxLines: 4),
                    ),
                ],
              ),
            if (job.error?.suggestsUpdate ?? false)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: TextButton.icon(
                    icon: const Icon(Icons.system_update_alt),
                    label: const Text('Update yt-dlp'),
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.maybeOf(context);
                      try {
                        final status = await ref
                            .read(mediaDownloaderProvider)
                            .updateEngine();
                        messenger?.showSnackBar(
                          SnackBar(
                            content: Text('yt-dlp update: ${status ?? 'done'}'),
                          ),
                        );
                      } on DownloadException catch (e) {
                        messenger?.showSnackBar(
                          SnackBar(content: Text(e.displayMessage)),
                        );
                      }
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Saved playlists kept in sync: last check, auto on/off, Sync now, remove.
class _SyncedPlaylistsSection extends ConsumerWidget {
  const _SyncedPlaylistsSection();

  String _ago(DateTime? t) {
    if (t == null) return 'never checked';
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'checked just now';
    if (d.inHours < 1) return 'checked ${d.inMinutes} min ago';
    if (d.inDays < 1) return 'checked ${d.inHours} h ago';
    return 'checked ${d.inDays} d ago';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final list = ref.watch(playlistSyncProvider);
    if (list.isEmpty) return const SizedBox.shrink();
    final sync = ref.read(playlistSyncProvider.notifier);
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Card(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: const Icon(Icons.sync),
              title: Text(
                'Synced playlists',
                style: theme.textTheme.titleMedium,
              ),
              subtitle: Text(
                'Checked every ${sync.interval.inHours} h while '
                'the app is open; only new videos are downloaded',
              ),
              trailing: TextButton(
                onPressed: sync.syncAll,
                child: const Text('Sync all'),
              ),
            ),
            for (final pl in list)
              ListTile(
                dense: true,
                title: Text(
                  pl.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(_ago(pl.lastSync)),
                leading: Switch(
                  value: pl.auto,
                  onChanged: (v) => sync.setAuto(pl.id, v),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Sync now',
                      icon: const Icon(Icons.sync),
                      onPressed: () => sync.syncNow(pl),
                    ),
                    IconButton(
                      tooltip: 'Stop syncing',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => sync.remove(pl.id),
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
