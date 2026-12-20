import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/podcasts/data/opml.dart';
import 'package:xml/xml.dart';

void main() {
  test('reads feeds from folders, once each', () {
    const source = '''<?xml version="1.0"?>
<opml version="1.0">
  <head><title>Export</title></head>
  <body>
    <outline text="News">
      <outline type="rss" text="Daily" xmlUrl="https://a.example/feed" />
      <outline type="rss" title="Weekly" text="W" xmlUrl=" https://b.example/rss " />
    </outline>
    <outline type="rss" text="Daily again" xmlUrl="https://a.example/feed" />
    <outline text="No feed here" />
  </body>
</opml>''';
    final feeds = parseOpml(source);
    expect(feeds.map((f) => f.feedUrl), [
      'https://a.example/feed',
      'https://b.example/rss',
    ]);
    expect(feeds.map((f) => f.title), ['Daily', 'Weekly']);
  });

  test('what it writes, it reads back', () {
    final xml = buildOpml(const [
      OpmlFeed(feedUrl: 'https://a.example/feed', title: 'Tom & Jerry'),
      OpmlFeed(feedUrl: 'https://b.example/rss'),
    ]);
    final back = parseOpml(xml);
    expect(back.map((f) => f.feedUrl), [
      'https://a.example/feed',
      'https://b.example/rss',
    ]);
    expect(back.first.title, 'Tom & Jerry');
    expect(back.last.title, 'https://b.example/rss');
  });

  test('not XML throws', () {
    expect(() => parseOpml('not xml at all <'), throwsA(isA<XmlException>()));
  });
}
