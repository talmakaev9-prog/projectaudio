import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/podcasts/data/feed_parser.dart';

const _rss = '''<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"
     xmlns:content="http://purl.org/rss/1.0/modules/content/">
  <channel>
    <title>Test Show</title>
    <link>https://example.com</link>
    <description>Plain description</description>
    <itunes:author>Jane Host</itunes:author>
    <itunes:summary>Summary wins</itunes:summary>
    <itunes:image href="https://example.com/art.jpg"/>
    <itunes:category text="Technology"><itunes:category text="Podcasting"/></itunes:category>
    <item>
      <title>Episode 2</title>
      <guid>ep-2</guid>
      <pubDate>Wed, 02 Oct 2024 13:00:00 +0200</pubDate>
      <itunes:duration>1:02:03</itunes:duration>
      <content:encoded><![CDATA[<p>Notes <b>2</b></p>]]></content:encoded>
      <enclosure url="https://example.com/2.mp3" length="100" type="audio/mpeg"/>
    </item>
    <item>
      <title>Episode 1 & friends</title>
      <pubDate>Tue, 01 Oct 2024 08:00:00 GMT</pubDate>
      <itunes:duration>59:59</itunes:duration>
      <enclosure url="https://example.com/1.mp3" type="audio/mpeg"/>
    </item>
    <item>
      <title>Blog post without audio</title>
    </item>
  </channel>
</rss>''';

void main() {
  group('parseFeed RSS', () {
    test('show info, categories and audio episodes', () {
      final f = parseFeed(_rss);
      expect(f.title, 'Test Show');
      expect(f.author, 'Jane Host');
      expect(f.description, 'Summary wins');
      expect(f.artworkUrl, 'https://example.com/art.jpg');
      expect(f.categories, containsAll(['Technology', 'Podcasting']));
      expect(f.episodes.length, 2); // item without enclosure skipped

      final e2 = f.episodes.first;
      expect(e2.guid, 'ep-2');
      expect(e2.enclosureUrl, 'https://example.com/2.mp3');
      expect(e2.durationMs, (3600 + 2 * 60 + 3) * 1000);
      expect(e2.description, contains('Notes'));
      expect(
        e2.publishMs,
        DateTime.utc(2024, 10, 2, 11).millisecondsSinceEpoch,
      );

      // Bare "&" in a title is tolerated; missing guid falls back to URL.
      final e1 = f.episodes.last;
      expect(e1.title, 'Episode 1 & friends');
      expect(e1.guid, 'https://example.com/1.mp3');
      expect(e1.durationMs, (59 * 60 + 59) * 1000);
    });

    test('rejects non-feeds', () {
      expect(
        () => parseFeed('<html><body>hi</body></html>'),
        throwsA(isA<FeedParseException>()),
      );
      expect(
        () => parseFeed('not xml at all <<<'),
        throwsA(isA<FeedParseException>()),
      );
    });
  });

  test('parseFeed Atom with enclosure links', () {
    const atom = '''<feed xmlns="http://www.w3.org/2005/Atom">
      <title>Atom Show</title>
      <author><name>Ann</name></author>
      <logo>https://example.com/logo.png</logo>
      <entry>
        <id>urn:1</id>
        <title>First</title>
        <published>2024-05-01T10:00:00Z</published>
        <link rel="alternate" href="https://example.com/1"/>
        <link rel="enclosure" href="https://example.com/1.m4a"/>
      </entry>
    </feed>''';
    final f = parseFeed(atom);
    expect(f.title, 'Atom Show');
    expect(f.author, 'Ann');
    expect(f.artworkUrl, 'https://example.com/logo.png');
    expect(f.episodes.single.enclosureUrl, 'https://example.com/1.m4a');
    expect(
      f.episodes.single.publishMs,
      DateTime.utc(2024, 5, 1, 10).millisecondsSinceEpoch,
    );
  });

  group('durations and dates', () {
    test('itunes:duration formats', () {
      expect(parseFeedDuration('3600'), 3600000);
      expect(parseFeedDuration('05:30'), 330000);
      expect(parseFeedDuration('1:00:00'), 3600000);
      expect(parseFeedDuration(''), isNull);
      expect(parseFeedDuration('abc'), isNull);
    });

    test('RFC 822 with named zones', () {
      expect(
        parseFeedDate('Mon, 07 Oct 2024 09:00:00 EST'),
        DateTime.utc(2024, 10, 7, 14),
      );
      expect(
        parseFeedDate('7 Oct 2024 09:00 GMT'),
        DateTime.utc(2024, 10, 7, 9),
      );
      expect(parseFeedDate('garbage'), isNull);
    });
  });
}
