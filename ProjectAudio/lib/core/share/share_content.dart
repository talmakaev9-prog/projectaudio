/// What gets shared for each kind of item. Pure functions (no platform
/// calls) so the wording and the local-vs-link choice are unit-tested.
///
/// Rules:
/// - Local audio (songs, files, recordings) is shared as the file itself.
/// - Remote items share a public link: a podcast's feed, an episode's audio
///   URL, a station's homepage or stream. Radiko shares radiko.jp's own
///   live page, never the proxy URL (it carries the proxy key).
library;

import 'package:path/path.dart' as p;

import '../../data/db/app_database.dart';

class ShareContent {
  const ShareContent({
    required this.title,
    this.text,
    this.url,
    this.files = const [],
  });

  /// Subject / share-sheet title.
  final String title;
  final String? text;
  final String? url;

  /// Absolute paths of local files to attach.
  final List<String> files;

  /// Text + link as one message (what a clipboard fallback copies).
  String get plainText => [
    if (text != null && text!.trim().isNotEmpty) text!.trim(),
    if (url != null && url!.trim().isNotEmpty) url!.trim(),
  ].join('\n');
}

String _trackLine(Track t) {
  final title = t.title ?? p.basenameWithoutExtension(t.path);
  final artist = t.artist;
  return artist == null || artist.isEmpty ? title : '$title — $artist';
}

/// One or more library songs, as audio files.
ShareContent shareTracks(List<Track> tracks) {
  if (tracks.length == 1) {
    final t = tracks.single;
    return ShareContent(
      title: t.title ?? p.basenameWithoutExtension(t.path),
      text: _trackLine(t),
      files: [t.path],
    );
  }
  return ShareContent(
    title: '${tracks.length} songs',
    files: [for (final t in tracks) t.path],
  );
}

/// Files from the file manager. Folders can't be attached and are skipped
/// by the caller.
ShareContent shareFiles(List<String> paths) => ShareContent(
  title: paths.length == 1
      ? p.basenameWithoutExtension(paths.single)
      : '${paths.length} files',
  files: paths,
);

/// A playlist as a readable track list (the files may be large or many;
/// the multi-select "Share" sends files when that is what you want).
ShareContent sharePlaylist(String name, List<Track> tracks) => ShareContent(
  title: name,
  text: [
    '$name · ${tracks.length} song${tracks.length == 1 ? '' : 's'}',
    for (var i = 0; i < tracks.length; i++)
      '${i + 1}. ${_trackLine(tracks[i])}',
  ].join('\n'),
);

/// Public live page for a Radiko station.
String radikoLiveUrl(String stationId) =>
    'https://radiko.jp/#!/live/$stationId';

/// A radio station. [radikoStationId] wins (radiko.jp page); otherwise the
/// homepage, then the stream address.
ShareContent shareStation({
  required String name,
  String? radikoStationId,
  String? homepage,
  String? streamUrl,
  String? nowPlaying,
}) {
  final url = radikoStationId != null && radikoStationId.isNotEmpty
      ? radikoLiveUrl(radikoStationId)
      : (homepage != null && homepage.isNotEmpty)
      ? homepage
      : streamUrl;
  return ShareContent(
    title: name,
    text: nowPlaying == null || nowPlaying.isEmpty
        ? '$name (live radio)'
        : '$name (live radio) — now: $nowPlaying',
    url: url,
  );
}

/// A podcast show: its RSS feed works in every podcast app.
ShareContent shareShow(Podcast show) => ShareContent(
  title: show.title ?? 'Podcast',
  text: [
    show.title ?? 'Podcast',
    if (show.author != null && show.author!.isNotEmpty) 'by ${show.author}',
  ].join(' '),
  url: show.feedUrl,
);

/// An episode: the published audio address (never the local download).
ShareContent shareEpisode({
  required String title,
  String? showTitle,
  required String audioUrl,
}) => ShareContent(
  title: title,
  text: showTitle == null || showTitle.isEmpty ? title : '$title — $showTitle',
  url: audioUrl,
);

/// A recording made in the app (local file).
ShareContent shareRecording(String path, {String? label}) => ShareContent(
  title: label ?? p.basenameWithoutExtension(path),
  files: [path],
);
