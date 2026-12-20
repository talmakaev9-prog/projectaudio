import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/data/repositories/podcast_repository.dart';
import 'package:projectaudio/features/podcasts/data/podcast_service.dart';

String _feed(String title) =>
    '''<?xml version="1.0"?>
<rss version="2.0"><channel><title>$title</title>
<item><title>Ep</title><guid>1</guid>
<enclosure url="https://cdn.example/1.mp3" type="audio/mpeg"/></item>
</channel></rss>''';

const _opml = '''<?xml version="1.0"?>
<opml version="2.0"><body>
  <outline type="rss" text="A" xmlUrl="https://a.example/feed"/>
  <outline type="rss" text="B" xmlUrl="https://b.example/feed"/>
  <outline type="rss" text="Gone" xmlUrl="https://gone.example/feed"/>
</body></opml>''';

void main() {
  late AppDatabase db;
  late PodcastRepository repo;
  late List<Uri> fetched;
  late PodcastService service;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = PodcastRepository(db);
    fetched = [];
    service = PodcastService(
      repo,
      client: MockClient((req) async {
        fetched.add(req.url);
        return switch (req.url.host) {
          'a.example' => http.Response(_feed('Show A'), 200),
          'b.example' => http.Response(_feed('Show B'), 200),
          _ => http.Response('not found', 404),
        };
      }),
    );
  });

  tearDown(() => db.close());

  test('follows new shows, skips followed ones, counts failures', () async {
    await repo.upsertPodcast(feedUrl: 'https://a.example/feed', title: 'A');

    final result = await service.importOpml(_opml);

    expect(result.added, 1);
    expect(result.failed, 1);
    expect(fetched.map((u) => u.host), isNot(contains('a.example')));
    final titles = (await repo.subscriptions()).map((s) => s.title);
    expect(titles, containsAll(['A', 'Show B']));
  });

  test('export lists followed shows only', () async {
    await repo.upsertPodcast(feedUrl: 'https://a.example/feed', title: 'A');
    await repo.upsertPodcast(
      feedUrl: 'https://preview.example/feed',
      subscribe: false,
    );
    final opml = await service.exportOpml();
    expect(opml, contains('https://a.example/feed'));
    expect(opml, isNot(contains('preview.example')));
  });

  test('a file that is not OPML is refused', () async {
    await expectLater(
      service.importOpml('<html'),
      throwsA(isA<PodcastException>()),
    );
  });
}
