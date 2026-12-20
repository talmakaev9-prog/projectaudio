import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/podcasts/data/podcast_directory.dart';
import 'package:projectaudio/features/podcasts/data/podcast_service.dart';

PodcastSearchResult _show(
  int id,
  String genre, {
  List<String> genres = const [],
}) => PodcastSearchResult(
  title: 'Show $id',
  feedUrl: 'https://f/$id',
  collectionId: id,
  genre: genre,
  genres: genres,
);

void main() {
  test('lookup results are put back in chart order; unknown ids drop', () {
    final shows = [_show(3, 'News'), _show(1, 'News'), _show(2, 'News')];
    expect(inChartOrder([1, 2, 9, 3], shows).map((s) => s.collectionId), [
      1,
      2,
      3,
    ]);
  });

  test('category matches come first, the rest follow', () {
    final shows = [
      _show(1, 'News'),
      _show(2, 'Comedy'),
      _show(3, 'Society & Culture', genres: ['Comedy', 'Podcasts']),
    ];
    expect(preferGenre(shows, 'Comedy').map((s) => s.collectionId), [2, 3, 1]);
  });

  test('iTunes search results carry Apple id and genres', () {
    final r = PodcastSearchResult.fromItunes({
      'collectionId': 42,
      'collectionName': 'The Show',
      'feedUrl': 'https://feed',
      'genres': ['Comedy', 'Podcasts'],
    })!;
    expect(r.collectionId, 42);
    expect(r.genres, ['Comedy', 'Podcasts']);
  });

  test('episodes: only podcastEpisode rows with audio; http becomes https', () {
    expect(
      DirectoryEpisode.fromItunes({'wrapperType': 'track', 'kind': 'podcast'}),
      isNull,
    );
    final e = DirectoryEpisode.fromItunes({
      'wrapperType': 'podcastEpisode',
      'trackName': 'Ep',
      'episodeUrl': 'http://cdn.example/ep.mp3',
      'trackTimeMillis': 60000,
      'releaseDate': '2026-12-01T10:00:00Z',
    })!;
    expect(e.audioUrl, 'https://cdn.example/ep.mp3');
    expect(e.duration, const Duration(minutes: 1));
    expect(e.publishedAt, isNotNull);
  });
}
