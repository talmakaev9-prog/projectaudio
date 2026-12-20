/// Podcast discovery state: charts, categories, previews, follow.
library;

import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/net/discovery_http.dart';
import '../../../data/audio/playback_source.dart';
import '../../../main.dart'
    show audioHandlerProvider, podcastRepositoryProvider;
import '../data/podcast_directory.dart';
import '../data/podcast_service.dart';
import 'podcast_providers.dart';

/// Store region from the device locale ("JP" → jp), US when unknown.
String deviceStoreCountry() {
  final cc = PlatformDispatcher.instance.locale.countryCode;
  return (cc == null || cc.length != 2) ? 'us' : cc.toLowerCase();
}

final podcastDirectoryProvider = Provider<PodcastDirectory>((ref) {
  final d = PodcastDirectory(
    country: deviceStoreCountry(),
    priority: ref.watch(networkPriorityProvider),
  );
  ref.onDispose(d.close);
  return d;
});

/// What the discovery screen lists.
sealed class DiscoverSection {
  const DiscoverSection();
}

class TopChart extends DiscoverSection {
  const TopChart();
  @override
  bool operator ==(Object other) => other is TopChart;
  @override
  int get hashCode => 0;
}

class CategorySection extends DiscoverSection {
  const CategorySection(this.category);
  final PodcastCategory category;
  @override
  bool operator ==(Object other) =>
      other is CategorySection && other.category.name == category.name;
  @override
  int get hashCode => category.name.hashCode;
}

class SearchSection extends DiscoverSection {
  const SearchSection(this.term);
  final String term;
  @override
  bool operator ==(Object other) =>
      other is SearchSection && other.term == term;
  @override
  int get hashCode => term.hashCode;
}

final discoverSectionProvider = StateProvider.autoDispose<DiscoverSection>(
  (ref) => const TopChart(),
);

/// Shows for a section. Kept while the screen is open (switching back to
/// a chip is instant), dropped when it closes.
final discoverResultsProvider = FutureProvider.autoDispose
    .family<List<PodcastSearchResult>, DiscoverSection>((ref, section) {
      final directory = ref.watch(podcastDirectoryProvider);
      return switch (section) {
        TopChart() => directory.top(),
        CategorySection(:final category) => directory.category(category),
        SearchSection(:final term) =>
          ref.read(podcastServiceProvider).search(term),
      };
    });

final previewEpisodesProvider = FutureProvider.autoDispose
    .family<List<DirectoryEpisode>, int>(
      (ref, collectionId) =>
          ref.watch(podcastDirectoryProvider).latestEpisodes(collectionId),
    );

/// Feed URLs of the shows you follow (for Follow / Following buttons).
final followedFeedsProvider = Provider<Set<String>>((ref) {
  final subs = ref.watch(subscriptionsProvider).valueOrNull ?? const [];
  return {for (final s in subs) s.feedUrl};
});

class DiscoverActions {
  DiscoverActions(this._ref);
  final Ref _ref;

  /// Fetches the feed and follows the show; returns its id.
  Future<int> follow(PodcastSearchResult show) =>
      _ref.read(podcastServiceProvider).openShow(show.feedUrl, subscribe: true);

  Future<void> unfollow(String feedUrl) async {
    final repo = _ref.read(podcastRepositoryProvider);
    final row = await repo.byFeedUrl(feedUrl);
    if (row != null) await repo.setSubscribed(row.id, false);
  }

  PlaybackSource _source(DirectoryEpisode e, PodcastSearchResult show) =>
      PlaybackSource(
        kind: PlaybackKind.episode,
        // Not in the database yet: a preview key the queue restore skips.
        key: 'preview:${e.audioUrl}',
        uri: e.audioUrl,
        title: e.title,
        artist: show.title,
        album: show.title,
        artworkUri: show.artworkUrl,
      );

  Future<void> play(DirectoryEpisode e, PodcastSearchResult show) =>
      _ref.read(audioHandlerProvider).setQueue([_source(e, show)]);

  Future<void> enqueue(DirectoryEpisode e, PodcastSearchResult show) =>
      _ref.read(audioHandlerProvider).enqueue(_source(e, show));
}

final discoverActionsProvider = Provider<DiscoverActions>(DiscoverActions.new);
