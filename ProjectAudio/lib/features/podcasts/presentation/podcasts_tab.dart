/// Podcasts: your shows, new episodes, downloaded episodes, discovery and
/// add-by-RSS.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/share/share_content.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart' show storageServiceProvider;
import '../application/podcast_providers.dart';
import 'podcast_discover_screen.dart';
import 'show_screen.dart';
import '../../../core/ui/motion.dart';

class PodcastsTab extends ConsumerWidget {
  const PodcastsTab({super.key});

  Future<void> _addByUrl(BuildContext context) async {
    final url = await textInputDialog(
      context,
      title: 'Add podcast by RSS feed',
      hint: 'https://example.com/feed.xml',
      confirmLabel: 'Open',
      keyboardType: TextInputType.url,
    );
    if (url == null || !context.mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ShowScreen.fromFeed(feedUrl: url)),
    );
  }

  /// Shares the followed shows as an .opml file for another app.
  Future<void> _exportOpml(BuildContext context, WidgetRef ref) async {
    if ((ref.read(subscriptionsProvider).valueOrNull ?? const []).isEmpty) {
      showSnack(context, 'Follow a show first');
      return;
    }
    final opml = await ref.read(podcastServiceProvider).exportOpml();
    final dir = await ref.read(storageServiceProvider).cacheDir();
    final file = File(p.join(dir.path, 'ProjectAudio podcasts.opml'));
    await file.writeAsString(opml);
    if (!context.mounted) return;
    await shareWithFeedback(
      context,
      ShareContent(title: 'ProjectAudio podcasts', files: [file.path]),
    );
  }

  /// Follows the shows in an OPML file at a link. An .opml file saved on
  /// the phone is imported from Files instead.
  Future<void> _importOpml(BuildContext context, WidgetRef ref) async {
    final url = await textInputDialog(
      context,
      title: 'Import shows from OPML',
      hint: 'Link to an .opml file',
      confirmLabel: 'Import',
      keyboardType: TextInputType.url,
    );
    if (url == null || !context.mounted) return;
    showSnack(context, 'Importing podcasts…');
    try {
      final result = await ref
          .read(podcastServiceProvider)
          .importOpmlFromUrl(url);
      if (context.mounted) showSnack(context, opmlImportSummary(result));
    } catch (e) {
      if (context.mounted) showSnack(context, '$e');
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return DefaultTabController(
      length: 3,
      animationDuration: context.motion.of(kTabScrollDuration),
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Podcasts'),
          actions: [
            IconButton(
              tooltip: 'Discover podcasts',
              icon: const Icon(Icons.explore_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const PodcastDiscoverScreen(),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Add by RSS URL',
              icon: const Icon(Icons.rss_feed),
              onPressed: () => _addByUrl(context),
            ),
            PopupMenuButton<String>(
              onSelected: (v) => switch (v) {
                'export' => _exportOpml(context, ref),
                _ => _importOpml(context, ref),
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'export',
                  child: Text('Export shows (OPML)'),
                ),
                PopupMenuItem(
                  value: 'import',
                  child: Text('Import shows (OPML)'),
                ),
              ],
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'My shows'),
              Tab(text: 'New'),
              Tab(text: 'Downloaded'),
            ],
          ),
        ),
        body: const TabBarView(
          children: [_ShowsView(), _NewView(), _DownloadedView()],
        ),
      ),
    );
  }
}

class _ShowsView extends ConsumerWidget {
  const _ShowsView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final subs = ref.watch(subscriptionsProvider);
    return subs.when(
      loading: () => centeredSpinner,
      error: (e, _) => ErrorState(message: '$e'),
      data: (shows) {
        if (shows.isEmpty) {
          return EmptyState(
            icon: Icons.podcasts,
            title: 'No shows yet',
            message:
                'Browse the charts and categories or search for a '
                'show. You can also paste an RSS feed with the feed button '
                'above.',
            actionLabel: 'Discover podcasts',
            onAction: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const PodcastDiscoverScreen()),
            ),
          );
        }
        return GridView.builder(
          padding: const EdgeInsets.all(12),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 180,
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 0.62,
          ),
          itemCount: shows.length,
          itemBuilder: (context, i) {
            final s = shows[i];
            return InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => ShowScreen(podcastId: s.id)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LayoutBuilder(
                    builder: (_, box) => Artwork(
                      source: s.artworkUrl,
                      size: box.maxWidth,
                      radius: 12,
                      icon: Icons.podcasts,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    s.title ?? s.feedUrl,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  if (s.author != null)
                    Text(
                      s.author!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// Unplayed episodes of every followed show, newest first. Pull down to
/// check all shows for new episodes.
class _NewView extends ConsumerWidget {
  const _NewView();

  Future<void> _refreshAll(BuildContext context, WidgetRef ref) async {
    final result = await ref.read(podcastServiceProvider).refreshAll();
    if (!context.mounted) return;
    final added = switch (result.added) {
      0 => 'No new episodes',
      1 => '1 new episode',
      final n => '$n new episodes',
    };
    final failed = switch (result.failed) {
      0 => null,
      1 => "1 show couldn't be checked",
      final n => "$n shows couldn't be checked",
    };
    showSnack(context, failed == null ? added : '$added · $failed');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final episodes = ref.watch(newEpisodesProvider);
    return episodes.when(
      loading: () => centeredSpinner,
      error: (e, _) => ErrorState(message: '$e'),
      data: (eps) {
        if (eps.isEmpty) {
          return EmptyState(
            icon: Icons.new_releases_outlined,
            title: 'Nothing new',
            message:
                'Unplayed episodes of the shows you follow appear here, '
                'newest first.',
            actionLabel: 'Check for new episodes',
            onAction: () => _refreshAll(context, ref),
          );
        }
        return RefreshIndicator(
          onRefresh: () => _refreshAll(context, ref),
          child: ListView.builder(
            physics: const AlwaysScrollableScrollPhysics(),
            itemCount: eps.length,
            itemBuilder: (context, i) => _ShowEpisodeTile(episode: eps[i]),
          ),
        );
      },
    );
  }
}

class _DownloadedView extends ConsumerWidget {
  const _DownloadedView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final downloaded = ref.watch(downloadedEpisodesProvider);
    return downloaded.when(
      loading: () => centeredSpinner,
      error: (e, _) => ErrorState(message: '$e'),
      data: (eps) {
        if (eps.isEmpty) {
          return const EmptyState(
            icon: Icons.download_done,
            title: 'No downloads',
            message: 'Download episodes from a show to listen offline.',
          );
        }
        return ListView.builder(
          itemCount: eps.length,
          itemBuilder: (context, i) => _ShowEpisodeTile(episode: eps[i]),
        );
      },
    );
  }
}

class _ShowEpisodeTile extends ConsumerWidget {
  const _ShowEpisodeTile({required this.episode});
  final Episode episode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final show = ref.watch(podcastProvider(episode.podcastId)).valueOrNull;
    return EpisodeTile(episode: episode, show: show, showArt: true);
  }
}
