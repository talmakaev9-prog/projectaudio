/// A podcast's page: artwork, details, RSS feed URL (copyable), follow /
/// unfollow, and its episodes with play and download controls.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/share/share_content.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart'
    show audioHandlerProvider, podcastRepositoryProvider;
import '../../player/application/player_providers.dart';
import '../../player/presentation/mini_player.dart';
import '../application/podcast_providers.dart';
import '../../../core/ui/motion.dart';

enum _Filter { all, downloaded, unplayed }

class ShowScreen extends ConsumerWidget {
  const ShowScreen({super.key, required int this.podcastId}) : feedUrl = null;
  const ShowScreen.fromFeed({super.key, required String this.feedUrl})
    : podcastId = null;

  final int? podcastId;
  final String? feedUrl;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = podcastId;
    if (id != null) return _ShowBody(podcastId: id);
    final opening = ref.watch(openShowProvider(feedUrl!));
    return opening.when(
      loading: () => Scaffold(appBar: AppBar(), body: centeredSpinner),
      error: (e, _) => Scaffold(
        appBar: AppBar(),
        body: ErrorState(
          message: '$e',
          onRetry: () => ref.invalidate(openShowProvider(feedUrl!)),
        ),
      ),
      data: (id) => _ShowBody(podcastId: id),
    );
  }
}

class _ShowBody extends ConsumerStatefulWidget {
  const _ShowBody({required this.podcastId});
  final int podcastId;

  @override
  ConsumerState<_ShowBody> createState() => _ShowBodyState();
}

class _ShowBodyState extends ConsumerState<_ShowBody> {
  _Filter _filter = _Filter.all;
  bool _refreshing = false;

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    try {
      final added = await ref
          .read(podcastServiceProvider)
          .refresh(widget.podcastId);
      if (mounted) {
        showSnack(
          context,
          added == 0 ? 'No new episodes' : '$added new episodes',
        );
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _toggleFollow(Podcast show) async {
    final repo = ref.read(podcastRepositoryProvider);
    final following = show.subscribedMs > 0;
    if (following) {
      final ok = await confirmDialog(
        context,
        title: 'Unfollow "${show.title ?? 'this show'}"?',
        message:
            'Downloaded episodes stay on your phone until you '
            'delete them.',
        confirmLabel: 'Unfollow',
      );
      if (!ok) return;
    }
    await repo.setSubscribed(show.id, !following);
    if (mounted) showSnack(context, following ? 'Unfollowed' : 'Following');
  }

  @override
  Widget build(BuildContext context) {
    final show = ref.watch(podcastProvider(widget.podcastId)).valueOrNull;
    final episodes = ref.watch(episodesProvider(widget.podcastId));
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          show?.title ?? 'Podcast',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (show != null)
            Builder(
              builder: (anchor) => IconButton(
                tooltip: 'Share show',
                icon: const Icon(Icons.share_outlined),
                onPressed: () => shareWithFeedback(anchor, shareShow(show)),
              ),
            ),
          IconButton(
            tooltip: 'Check for new episodes',
            icon: _refreshing
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            onPressed: _refreshing ? null : _refresh,
          ),
        ],
      ),
      bottomNavigationBar: const MiniPlayer(),
      body: show == null
          ? centeredSpinner
          : CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: _header(context, show, theme)),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: SegmentedButton<_Filter>(
                      segments: const [
                        ButtonSegment(value: _Filter.all, label: Text('All')),
                        ButtonSegment(
                          value: _Filter.downloaded,
                          label: Text('Downloaded'),
                        ),
                        ButtonSegment(
                          value: _Filter.unplayed,
                          label: Text('Unplayed'),
                        ),
                      ],
                      selected: {_filter},
                      onSelectionChanged: (s) =>
                          setState(() => _filter = s.first),
                    ),
                  ),
                ),
                ...episodes.when<List<Widget>>(
                  loading: () => [
                    const SliverToBoxAdapter(child: centeredSpinner),
                  ],
                  error: (e, _) => [
                    SliverToBoxAdapter(child: ErrorState(message: '$e')),
                  ],
                  data: (all) {
                    final list = switch (_filter) {
                      _Filter.all => all,
                      _Filter.downloaded =>
                        all
                            .where(
                              (e) => statusOf(e) == DownloadStatus.completed,
                            )
                            .toList(),
                      _Filter.unplayed =>
                        all.where((e) => !e.completed).toList(),
                    };
                    if (list.isEmpty) {
                      return [
                        const SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.all(32),
                            child: Center(child: Text('No episodes here')),
                          ),
                        ),
                      ];
                    }
                    return [
                      SliverList.builder(
                        itemCount: list.length,
                        itemBuilder: (_, i) =>
                            EpisodeTile(episode: list[i], show: show),
                      ),
                    ];
                  },
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 24)),
              ],
            ),
    );
  }

  Widget _header(BuildContext context, Podcast show, ThemeData theme) {
    final following = show.subscribedMs > 0;
    final description = stripHtml(show.description);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Artwork(
                source: show.artworkUrl,
                size: 120,
                radius: 12,
                icon: Icons.podcasts,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      show.title ?? 'Podcast',
                      style: theme.textTheme.titleLarge,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (show.author != null)
                      Text(show.author!, style: theme.textTheme.bodyMedium),
                    const SizedBox(height: 8),
                    following
                        ? FilledButton.tonalIcon(
                            onPressed: () => _toggleFollow(show),
                            icon: const Icon(Icons.check),
                            label: const Text('Following'),
                          )
                        : FilledButton.icon(
                            onPressed: () => _toggleFollow(show),
                            icon: const Icon(Icons.add),
                            label: const Text('Follow'),
                          ),
                  ],
                ),
              ),
            ],
          ),
          if (show.categories != null) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final c in show.categories!.split(', ').toSet())
                  Chip(label: Text(c), visualDensity: VisualDensity.compact),
              ],
            ),
          ],
          if (description.isNotEmpty)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('About'),
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: SelectableText(description),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.rss_feed),
            title: const Text('RSS feed'),
            subtitle: SelectableText(show.feedUrl, maxLines: 2),
            trailing: IconButton(
              tooltip: 'Copy feed URL',
              icon: const Icon(Icons.copy),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: show.feedUrl));
                if (context.mounted) showSnack(context, 'Feed URL copied');
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// "12 min left" for an episode that was started and not finished,
/// "Started" when the feed gives no length.
String? episodeTimeLeft(Episode e) {
  if (e.completed || e.positionMs <= 0) return null;
  final total = e.durationMs;
  if (total == null || total <= 0) return 'Started';
  final minutes = ((total - e.positionMs) / 60000).ceil();
  return minutes <= 0 ? null : '$minutes min left';
}

/// One episode: tap to play (downloaded copy preferred), download control
/// on the right, more actions in the menu.
class EpisodeTile extends ConsumerWidget {
  const EpisodeTile({
    super.key,
    required this.episode,
    required this.show,
    this.showArt = false,
  });

  final Episode episode;
  final Podcast? show;
  final bool showArt;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final e = episode;
    final progress = ref.watch(episodeDownloadsProvider)[e.id];
    final status = statusOf(e);
    final current = ref.watch(mediaItemProvider).valueOrNull;
    final isCurrent = current?.id == 'episode:${e.id}';
    final theme = Theme.of(context);
    final downloads = ref.read(episodeDownloadsProvider.notifier);

    final timeLeft = episodeTimeLeft(e);
    final meta = [
      if (e.publishMs != null)
        formatDate(DateTime.fromMillisecondsSinceEpoch(e.publishMs!)),
      if (formatMs(e.durationMs) != null) formatMs(e.durationMs)!,
      if (e.completed) 'Played',
      if (timeLeft != null) timeLeft,
      if (status == DownloadStatus.failed && progress == null)
        'Download failed${e.errorText == null ? '' : ': ${e.errorText}'}',
      if (status == DownloadStatus.paused && progress == null) 'Paused',
    ].join(' · ');

    Widget trailing;
    if (progress != null) {
      trailing = IconButton(
        tooltip: 'Pause download',
        onPressed: () => downloads.pause(e.id),
        icon: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox.square(
              dimension: 28,
              child: CircularProgressIndicator(
                value: progress.fraction,
                strokeWidth: 3,
              ),
            ),
            const Icon(Icons.pause, size: 16),
          ],
        ),
      );
    } else if (status == DownloadStatus.completed) {
      trailing = Icon(Icons.download_done, color: theme.colorScheme.primary);
    } else if (status == DownloadStatus.failed) {
      trailing = IconButton(
        tooltip: 'Retry download',
        icon: Icon(Icons.refresh, color: theme.colorScheme.error),
        onPressed: () => downloads.start(e, show: show),
      );
    } else if (status == DownloadStatus.paused) {
      trailing = IconButton(
        tooltip: 'Resume download',
        icon: const Icon(Icons.play_for_work),
        onPressed: () => downloads.start(e, show: show),
      );
    } else {
      trailing = IconButton(
        tooltip: 'Download',
        icon: const Icon(Icons.download_outlined),
        onPressed: () => downloads.start(e, show: show),
      );
    }

    return ListTile(
      leading: showArt
          ? Artwork(source: show?.artworkUrl, size: 48, icon: Icons.podcasts)
          : null,
      title: Text(
        e.title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: isCurrent
            ? TextStyle(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              )
            : e.completed
            ? TextStyle(color: theme.disabledColor)
            : null,
      ),
      subtitle: meta.isEmpty ? null : Text(meta, maxLines: 2),
      onTap: () => ref.read(audioHandlerProvider).setQueue([
        episodeSource(e, show: show),
      ]),
      onLongPress: () => _menu(context, ref),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          trailing,
          IconButton(
            tooltip: 'More',
            icon: const Icon(Icons.more_vert),
            onPressed: () => _menu(context, ref),
          ),
        ],
      ),
    );
  }

  Future<void> _menu(BuildContext context, WidgetRef ref) async {
    final e = episode;
    final status = statusOf(e);
    final active = ref.read(episodeDownloadsProvider).containsKey(e.id);
    final repo = ref.read(podcastRepositoryProvider);
    final downloads = ref.read(episodeDownloadsProvider.notifier);
    final action = await showModalBottomSheet<String>(
      context: context,
      sheetAnimationStyle: context.motion.sheet,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.playlist_play),
              title: const Text('Play next'),
              onTap: () => Navigator.pop(ctx, 'next'),
            ),
            ListTile(
              leading: const Icon(Icons.queue_music),
              title: const Text('Add to queue'),
              onTap: () => Navigator.pop(ctx, 'queue'),
            ),
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('Share episode'),
              onTap: () => Navigator.pop(ctx, 'share'),
            ),
            ListTile(
              leading: Icon(e.completed ? Icons.replay : Icons.done_all),
              title: Text(e.completed ? 'Mark as unplayed' : 'Mark as played'),
              onTap: () => Navigator.pop(ctx, 'played'),
            ),
            if (active ||
                status == DownloadStatus.paused ||
                status == DownloadStatus.failed)
              ListTile(
                leading: const Icon(Icons.cancel_outlined),
                title: const Text('Cancel download'),
                onTap: () => Navigator.pop(ctx, 'cancel'),
              ),
            if (status == DownloadStatus.completed)
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete download'),
                onTap: () => Navigator.pop(ctx, 'delete'),
              ),
            ListTile(
              leading: const Icon(Icons.notes),
              title: const Text('Show notes'),
              onTap: () => Navigator.pop(ctx, 'notes'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case 'next':
        await ref
            .read(audioHandlerProvider)
            .playNext(episodeSource(e, show: show));
        if (context.mounted) showSnack(context, 'Playing next');
      case 'queue':
        await ref
            .read(audioHandlerProvider)
            .enqueue(episodeSource(e, show: show));
        if (context.mounted) showSnack(context, 'Added to queue');
      case 'share':
        await shareWithFeedback(
          context,
          shareEpisode(
            title: e.title,
            showTitle: show?.title,
            audioUrl: e.enclosureUrl,
          ),
        );
      case 'played':
        await repo.setPlayed(e.id, !e.completed);
      case 'cancel':
        await downloads.cancel(e, show: show);
      case 'delete':
        final ok = await confirmDialog(
          context,
          title: 'Delete download?',
          message: 'You can download it again later.',
          confirmLabel: 'Delete',
          destructive: true,
        );
        if (ok) await downloads.deleteFile(e);
      case 'notes':
        await showDialog<void>(
          context: context,
          animationStyle: context.motion.dialog,
          builder: (ctx) => AlertDialog(
            title: Text(e.title),
            content: SingleChildScrollView(
              child: SelectableText(
                stripHtml(e.description).isEmpty
                    ? 'No show notes.'
                    : stripHtml(e.description),
              ),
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
  }
}
