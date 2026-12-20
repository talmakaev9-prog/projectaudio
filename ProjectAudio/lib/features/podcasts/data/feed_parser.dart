/// RSS 2.0 (+ iTunes tags) and Atom podcast feed parser that tolerates the
/// usual real-world breakage: unknown namespaces, bare `&`, missing GUIDs,
/// odd date and duration formats, items without audio.
library;

import 'package:xml/xml.dart';

import '../../../data/repositories/podcast_repository.dart' show EpisodeData;

class ParsedFeed {
  const ParsedFeed({
    required this.title,
    required this.episodes,
    this.author,
    this.description,
    this.artworkUrl,
    this.categories = const [],
    this.link,
  });

  final String title;
  final String? author;
  final String? description;
  final String? artworkUrl;
  final List<String> categories;
  final String? link;
  final List<EpisodeData> episodes;
}

class FeedParseException implements Exception {
  const FeedParseException(this.message);
  final String message;
  @override
  String toString() => 'FeedParseException: $message';
}

/// Parses [source] (feed XML). Throws [FeedParseException] when it is not a
/// feed at all.
ParsedFeed parseFeed(String source) {
  final doc = _parseLenient(source);
  final root = doc.rootElement;
  switch (root.name.local.toLowerCase()) {
    case 'rss':
    case 'rdf':
      final channel = _child(root, 'channel');
      if (channel == null)
        throw const FeedParseException('RSS without channel');
      return _parseRss(channel, root);
    case 'feed':
      return _parseAtom(root);
    default:
      throw FeedParseException('Not a podcast feed (<${root.name.local}>)');
  }
}

XmlDocument _parseLenient(String source) {
  var text = source.trim();
  // Strip a BOM / junk before the first tag.
  final first = text.indexOf('<');
  if (first > 0) text = text.substring(first);
  try {
    return XmlDocument.parse(text);
  } on XmlException {
    // Common breakage: unescaped ampersands and control characters.
    final fixed = text
        .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '')
        .replaceAllMapped(
          RegExp(r'&(?!(?:[a-zA-Z][a-zA-Z0-9]*|#[0-9]+|#x[0-9a-fA-F]+);)'),
          (_) => '&amp;',
        );
    try {
      return XmlDocument.parse(fixed);
    } on XmlException catch (e) {
      throw FeedParseException('Malformed XML: ${e.message}');
    }
  }
}

// ---------------------------------------------------------------- RSS

ParsedFeed _parseRss(XmlElement channel, XmlElement root) {
  final title = _text(_child(channel, 'title')) ?? 'Untitled podcast';
  final author =
      _text(_child(channel, 'author', prefix: 'itunes')) ??
      _text(_child(channel, 'managingEditor')) ??
      _text(_child(_child(channel, 'owner', prefix: 'itunes'), 'name'));
  final description =
      _text(_child(channel, 'summary', prefix: 'itunes')) ??
      _text(_child(channel, 'description'));
  final artwork =
      _child(channel, 'image', prefix: 'itunes')?.getAttribute('href') ??
      _text(_child(_child(channel, 'image', prefix: ''), 'url'));

  final categories = <String>{};
  for (final c in channel.descendantElements) {
    if (c.name.local != 'category') continue;
    final v = c.getAttribute('text') ?? c.innerText.trim();
    if (v.isNotEmpty) categories.add(v);
  }

  // RSS 1.0 puts items next to the channel instead of inside it.
  final items = [
    ..._children(channel, 'item'),
    if (root.name.local.toLowerCase() == 'rdf') ..._children(root, 'item'),
  ];

  final episodes = <EpisodeData>[];
  final seen = <String>{};
  for (final item in items) {
    final enclosure = _child(item, 'enclosure');
    var url = enclosure?.getAttribute('url')?.trim();
    url ??= _child(item, 'content', prefix: 'media')?.getAttribute('url');
    if (url == null || url.isEmpty) continue; // not an audio episode
    final guid = _text(_child(item, 'guid')) ?? url;
    if (!seen.add(guid)) continue;
    episodes.add(
      EpisodeData(
        guid: guid,
        title: _text(_child(item, 'title')) ?? 'Untitled episode',
        enclosureUrl: url,
        description:
            _text(_child(item, 'encoded', prefix: 'content')) ??
            _text(_child(item, 'summary', prefix: 'itunes')) ??
            _text(_child(item, 'description')),
        publishMs: parseFeedDate(
          _text(_child(item, 'pubDate')) ??
              _text(_child(item, 'date', prefix: 'dc')),
        )?.millisecondsSinceEpoch,
        durationMs: parseFeedDuration(
          _text(_child(item, 'duration', prefix: 'itunes')),
        ),
      ),
    );
  }

  return ParsedFeed(
    title: title,
    author: author,
    description: description,
    artworkUrl: artwork,
    categories: categories.toList(),
    link: _text(_child(channel, 'link', prefix: '')),
    episodes: episodes,
  );
}

// ---------------------------------------------------------------- Atom

ParsedFeed _parseAtom(XmlElement feed) {
  final episodes = <EpisodeData>[];
  for (final entry in _children(feed, 'entry')) {
    String? url;
    for (final link in _children(entry, 'link')) {
      if (link.getAttribute('rel') == 'enclosure') {
        url = link.getAttribute('href');
        break;
      }
    }
    if (url == null || url.isEmpty) continue;
    episodes.add(
      EpisodeData(
        guid: _text(_child(entry, 'id')) ?? url,
        title: _text(_child(entry, 'title')) ?? 'Untitled episode',
        enclosureUrl: url,
        description:
            _text(_child(entry, 'summary')) ?? _text(_child(entry, 'content')),
        publishMs: parseFeedDate(
          _text(_child(entry, 'published')) ?? _text(_child(entry, 'updated')),
        )?.millisecondsSinceEpoch,
        durationMs: parseFeedDuration(
          _text(_child(entry, 'duration', prefix: 'itunes')),
        ),
      ),
    );
  }
  return ParsedFeed(
    title: _text(_child(feed, 'title')) ?? 'Untitled podcast',
    author: _text(_child(_child(feed, 'author'), 'name')),
    description: _text(_child(feed, 'subtitle')),
    artworkUrl: _text(_child(feed, 'logo')) ?? _text(_child(feed, 'icon')),
    episodes: episodes,
  );
}

// ---------------------------------------------------------------- helpers

/// First child element named [local]. [prefix]: null = any namespace,
/// '' = no prefix, otherwise that prefix only.
XmlElement? _child(XmlElement? parent, String local, {String? prefix}) {
  if (parent == null) return null;
  for (final e in parent.childElements) {
    if (e.name.local != local) continue;
    if (prefix == null || (e.name.prefix ?? '') == prefix) return e;
  }
  return null;
}

Iterable<XmlElement> _children(XmlElement parent, String local) =>
    parent.childElements.where((e) => e.name.local == local);

String? _text(XmlElement? e) {
  final t = e?.innerText.trim();
  return (t == null || t.isEmpty) ? null : t;
}

const _months = {
  'jan': 1,
  'feb': 2,
  'mar': 3,
  'apr': 4,
  'may': 5,
  'jun': 6,
  'jul': 7,
  'aug': 8,
  'sep': 9,
  'oct': 10,
  'nov': 11,
  'dec': 12,
};

const _zones = {
  'gmt': 0,
  'ut': 0,
  'utc': 0,
  'z': 0,
  'est': -5,
  'edt': -4,
  'cst': -6,
  'cdt': -5,
  'mst': -7,
  'mdt': -6,
  'pst': -8,
  'pdt': -7,
  'jst': 9,
};

/// RFC 822 (`Wed, 02 Oct 2002 13:00:00 +0000`) or ISO 8601. Returns UTC.
DateTime? parseFeedDate(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  final s = raw.trim();
  final iso = DateTime.tryParse(s);
  if (iso != null) return iso.toUtc();

  final m = RegExp(
    r'(\d{1,2})\s+([A-Za-z]{3})[A-Za-z]*\s+(\d{2,4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([+-]\d{4}|[A-Za-z]+)?',
  ).firstMatch(s);
  if (m == null) return null;
  final month = _months[m.group(2)!.toLowerCase()];
  if (month == null) return null;
  var year = int.parse(m.group(3)!);
  if (year < 100) year += 2000;
  var dt = DateTime.utc(
    year,
    month,
    int.parse(m.group(1)!),
    int.parse(m.group(4)!),
    int.parse(m.group(5)!),
    int.tryParse(m.group(6) ?? '') ?? 0,
  );
  final zone = m.group(7);
  if (zone != null) {
    if (zone.startsWith('+') || zone.startsWith('-')) {
      final sign = zone.startsWith('-') ? -1 : 1;
      final h = int.parse(zone.substring(1, 3));
      final min = int.parse(zone.substring(3, 5));
      dt = dt.subtract(Duration(minutes: sign * (h * 60 + min)));
    } else {
      final offset = _zones[zone.toLowerCase()];
      if (offset != null) dt = dt.subtract(Duration(hours: offset));
    }
  }
  return dt;
}

/// `itunes:duration`: `3600`, `59:59`, `1:02:03` (also `1:02:03.500`).
int? parseFeedDuration(String? raw) {
  if (raw == null) return null;
  final s = raw.trim();
  if (s.isEmpty) return null;
  final parts = s.split(':');
  if (parts.length > 3) return null;
  var seconds = 0.0;
  for (final part in parts) {
    final v = double.tryParse(part);
    if (v == null) return null;
    seconds = seconds * 60 + v;
  }
  return seconds <= 0 ? null : (seconds * 1000).round();
}
