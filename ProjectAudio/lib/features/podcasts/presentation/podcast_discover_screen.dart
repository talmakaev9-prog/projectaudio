/// Find podcasts: search, top charts for your region, categories, and a
/// preview sheet (details, latest episodes to play or queue, follow,
/// share, open the full show).
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/share/share_content.dart';
import '../../../core/ui/common.dart';
import '../../../core/ui/share_feedback.dart';
import '../application/discover_providers.dart';
import '../data/podcast_directory.dart';
import '../data/podcast_service.dart';
import 'show_screen.dart';
import '../../../core/ui/motion.dart';

class PodcastDiscoverScreen extends ConsumerStatefulWidget {
  const PodcastDiscoverScreen({super.key});

  @override
  ConsumerState<PodcastDiscoverScreen> createState() =>
      _PodcastDiscoverScreenState();
}

class _PodcastDiscoverScreenState extends ConsumerState<PodcastDiscoverScreen> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _show(DiscoverSection s) =>
      ref.read(discoverSectionProvider.notifier).state = s;

  void _submit(String text) {
    final term = text.trim();
    _show(term.isEmpty ? const TopChart() : SearchSection(term));
  }

  @override
  Widget build(BuildContext context) {
    final section = ref.watch(discoverSectionProvider);
    final results = ref.watch(discoverResultsProvider(section));
    final searching = section is SearchSection;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Discover podcasts'),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(64),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: SearchBar(
              controller: _search,
              hintText: 'Search shows, hosts or topics',
              leading: const Icon(Icons.search),
              textInputAction: TextInputAction.search,
              onSubmitted: _submit,
              trailing: [
                if (searching)
                  IconButton(
                    tooltip: 'Clear search',
                    icon: const Icon(Icons.clear),
                    onPressed: () {
                      _search.clear();
                      _show(const TopChart());
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
      body: Column(
        children: [
          SizedBox(
            height: 48,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              children: [
                _chip('Top charts', const TopChart(), section),
                for (final c in PodcastCategory.all)
                  _chip(c.name, CategorySection(c), section),
              ],
            ),
          ),
          Expanded(
            child: results.when(
              loading: () => centeredSpinner,
              error: (e, _) => ErrorState(
                message: e is PodcastException ? e.message : '$e',
                onRetry: () => ref.invalidate(discoverResultsProvider(section)),
              ),
              data: (shows) => shows.isEmpty
                  ? EmptyState(
                      icon: Icons.search_off,
                      title: switch (section) {
                        SearchSection(:final term) =>
                          'No shows found for "$term"',
                        _ => 'Nothing here right now',
                      },
                      message: searching
                          ? 'Try the show\'s exact name or a host.'
                          : 'Pull to refresh or pick another category.',
                    )
                  : RefreshIndicator(
                      onRefresh: () async =>
                          ref.invalidate(discoverResultsProvider(section)),
                      child: ListView.builder(
                        padding: const EdgeInsets.only(bottom: 24),
                        itemCount: shows.length + 1,
                        itemBuilder: (context, i) {
                          if (i == 0) return _SectionHeader(section: section);
                          return _ShowTile(
                            show: shows[i - 1],
                            rank: section is TopChart ? i : null,
                          );
                        },
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip(String label, DiscoverSection value, DiscoverSection current) =>
      Padding(
        padding: const EdgeInsets.only(right: 6),
        child: ChoiceChip(
          label: Text(label),
          selected: current == value,
          onSelected: (_) {
            _search.clear();
            _show(value);
          },
        ),
      );
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.section});
  final DiscoverSection section;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = switch (section) {
      TopChart() =>
        'Most popular in ${deviceStoreCountry().toUpperCase()} right now',
      CategorySection(:final category) => category.name,
      SearchSection(:final term) => 'Results for "$term"',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

class _ShowTile extends ConsumerWidget {
  const _ShowTile({required this.show, this.rank});
  final PodcastSearchResult show;
  final int? rank;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (rank != null)
            SizedBox(
              width: 28,
              child: Text(
                '$rank',
                textAlign: TextAlign.center,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          Artwork(source: show.artworkUrl, size: 56, icon: Icons.podcasts),
        ],
      ),
      title: Text(show.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (show.author != null) show.author!,
          if (show.genre != null) show.genre!,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: _FollowButton(show: show, compact: true),
      onTap: () => showPodcastPreview(context, show),
    );
  }
}

/// Follow / Following, with a spinner while the feed is fetched.
class _FollowButton extends ConsumerStatefulWidget {
  const _FollowButton({required this.show, this.compact = false});
  final PodcastSearchResult show;
  final bool compact;

  @override
  ConsumerState<_FollowButton> createState() => _FollowButtonState();
}

class _FollowButtonState extends ConsumerState<_FollowButton> {
  bool _busy = false;

  Future<void> _toggle(bool following) async {
    setState(() => _busy = true);
    final actions = ref.read(discoverActionsProvider);
    try {
      if (following) {
        await actions.unfollow(widget.show.feedUrl);
      } else {
        await actions.follow(widget.show);
        if (mounted) showSnack(context, 'Following "${widget.show.title}"');
      }
    } on PodcastException catch (e) {
      if (mounted) showSnack(context, e.message);
    } catch (e) {
      if (mounted) showSnack(context, 'Couldn\'t follow this show: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final following = ref
        .watch(followedFeedsProvider)
        .contains(widget.show.feedUrl);
    final label = following ? 'Following' : 'Follow';
    final icon = _busy
        ? const SizedBox.square(
            dimension: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Icon(following ? Icons.check : Icons.add, size: 18);
    final onPressed = _busy ? null : () => _toggle(following);
    // Same width in both states: the row doesn't jump when it flips.
    return SizedBox(
      width: widget.compact ? 124 : null,
      child: following
          ? OutlinedButton.icon(
              onPressed: onPressed,
              icon: icon,
              label: Text(label),
            )
          : FilledButton.tonalIcon(
              onPressed: onPressed,
              icon: icon,
              label: Text(label),
            ),
    );
  }
}

/// Bottom sheet with the show's details and its latest episodes.
Future<void> showPodcastPreview(
  BuildContext context,
  PodcastSearchResult show,
) {
  return showModalBottomSheet<void>(
    context: context,
    sheetAnimationStyle: context.motion.sheet,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      builder: (context, scroll) =>
          _PreviewSheet(show: show, scrollController: scroll),
    ),
  );
}

class _PreviewSheet extends ConsumerWidget {
  const _PreviewSheet({required this.show, required this.scrollController});
  final PodcastSearchResult show;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final id = show.collectionId;
    final episodes = id == null ? null : ref.watch(previewEpisodesProvider(id));
    final actions = ref.read(discoverActionsProvider);

    return ListView(
      controller: scrollController,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Artwork(
              source: show.artworkUrl,
              size: 112,
              radius: 12,
              icon: Icons.podcasts,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    show.title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleLarge,
                  ),
                  if (show.author != null)
                    Text(
                      show.author!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  const SizedBox(height: 4),
                  Text(
                    [
                      if (show.genre != null) show.genre!,
                      if (show.episodeCount != null)
                        '${show.episodeCount} episodes',
                    ].join(' · '),
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _FollowButton(show: show),
            OutlinedButton.icon(
              onPressed: () {
                Navigator.pop(context);
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => ShowScreen.fromFeed(feedUrl: show.feedUrl),
                  ),
                );
              },
              icon: const Icon(Icons.open_in_full, size: 18),
              label: const Text('All episodes'),
            ),
            Builder(
              builder: (anchor) => IconButton(
                tooltip: 'Share show',
                icon: const Icon(Icons.share_outlined),
                onPressed: () => shareWithFeedback(
                  anchor,
                  ShareContent(
                    title: show.title,
                    text: show.author == null
                        ? show.title
                        : '${show.title} by ${show.author}',
                    url: show.feedUrl,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        Text('Latest episodes', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        if (episodes == null)
          const _Note('Open the show to see its episodes.')
        else
          ...episodes.when<List<Widget>>(
            loading: () => const <Widget>[
              Padding(padding: EdgeInsets.all(24), child: centeredSpinner),
            ],
            error: (e, _) => [
              _Note(e is PodcastException ? e.message : '$e'),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => ref.invalidate(previewEpisodesProvider(id!)),
                  child: const Text('Retry'),
                ),
              ),
            ],
            data: (list) => list.isEmpty
                ? const [_Note('No episodes listed yet.')]
                : [
                    for (final e in list)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          e.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          [
                            if (e.publishedAt != null)
                              formatDate(e.publishedAt!),
                            if (e.duration != null) formatDuration(e.duration!),
                          ].join(' · '),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: 'Add to queue',
                              icon: const Icon(Icons.queue_music),
                              onPressed: () async {
                                await actions.enqueue(e, show);
                                if (context.mounted) {
                                  showSnack(context, 'Added to queue');
                                }
                              },
                            ),
                            IconButton.filledTonal(
                              tooltip: 'Play',
                              icon: const Icon(Icons.play_arrow),
                              onPressed: () => actions.play(e, show),
                            ),
                          ],
                        ),
                      ),
                  ],
          ),
      ],
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );
}
