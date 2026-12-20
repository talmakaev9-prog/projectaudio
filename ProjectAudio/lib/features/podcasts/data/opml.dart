/// OPML, the file podcast apps use to move a list of followed shows from
/// one app to another.
library;

import 'package:xml/xml.dart';

class OpmlFeed {
  const OpmlFeed({required this.feedUrl, this.title});

  final String feedUrl;
  final String? title;
}

String buildOpml(List<OpmlFeed> feeds) {
  final b = XmlBuilder()..processing('xml', 'version="1.0" encoding="UTF-8"');
  b.element(
    'opml',
    attributes: {'version': '2.0'},
    nest: () {
      b.element(
        'head',
        nest: () => b.element('title', nest: 'ProjectAudio podcasts'),
      );
      b.element(
        'body',
        nest: () {
          for (final f in feeds) {
            final name = f.title ?? f.feedUrl;
            b.element(
              'outline',
              attributes: {
                'type': 'rss',
                'text': name,
                'title': name,
                'xmlUrl': f.feedUrl,
              },
            );
          }
        },
      );
    },
  );
  return b.buildDocument().toXmlString(pretty: true);
}

/// Every feed in an OPML file, folders included, each address once.
/// Throws [XmlException] when [source] is not XML.
List<OpmlFeed> parseOpml(String source) {
  final feeds = <OpmlFeed>[];
  final seen = <String>{};
  for (final o in XmlDocument.parse(source).findAllElements('outline')) {
    final url = (o.getAttribute('xmlUrl') ?? o.getAttribute('xmlurl'))?.trim();
    if (url == null || url.isEmpty || !seen.add(url)) continue;
    final title = (o.getAttribute('title') ?? o.getAttribute('text'))?.trim();
    feeds.add(
      OpmlFeed(
        feedUrl: url,
        title: title == null || title.isEmpty ? null : title,
      ),
    );
  }
  return feeds;
}
