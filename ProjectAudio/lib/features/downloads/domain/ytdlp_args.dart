/// Pure builders for yt-dlp command lines.
///
/// The SoundCloud preset is a port of scdl 3.x (`scdl/scdl.py`,
/// `_build_ytdl_params`), which is itself a thin wrapper around yt-dlp.
/// scdl's Python-only patches (MutagenPP, OuttmplPP, `--thumbnail-id`,
/// byte-based `--trim-filenames`, `--sync`) cannot be loaded into the bundled
/// yt-dlp, so they are replaced by stock yt-dlp options:
///   - MutagenPP            → `--embed-metadata` / `--embed-thumbnail` (ffmpeg)
///   - OuttmplPP            → one template using `%(playlist_index&{}. |)s`
///   - `--trim-filenames Nb` → `--trim-filenames 200` (characters)
///   - `--sync`             → `--download-archive` ("only new tracks")
///
/// SoundCloud Go+ tracks: without a Go+ account SoundCloud only serves a
/// 30-second snippet, which yt-dlp exposes as formats whose id contains
/// `preview` (`hls_aac_160k_preview`, …). The format selector excludes them,
/// so such tracks fail with "Requested format is not available" instead of
/// silently saving a 30-second file.
library;

import 'media_downloader.dart';

class YtDlpArgs {
  YtDlpArgs._();

  /// Info request: one JSON document; playlists listed flat and capped so a
  /// big profile/likes page does not page through thousands of items.
  static List<String> info({
    required MediaSite site,
    String? soundcloudAuthToken,
    int playlistCap = 100,
  }) => [
    '--dump-single-json',
    '--flat-playlist',
    '--playlist-end',
    '$playlistCap',
    '--no-warnings',
    if (site == MediaSite.soundcloud) ...soundcloudAuth(soundcloudAuthToken),
  ];

  /// Full playlist listing (every entry, flat) used to download a YouTube
  /// playlist one video at a time.
  static List<String> playlistListing() => const [
    '--dump-single-json',
    '--flat-playlist',
    '--yes-playlist',
    '--no-warnings',
  ];

  /// Options shared by every download. [printFile] receives one final file
  /// path per line (`after_move:filepath`), so the app knows what to index.
  static List<String> common({required String printFile}) => [
    '--newline',
    '--no-mtime',
    '--windows-filenames', // safe for SAF trees and FAT-formatted cards
    '--trim-filenames',
    '200',
    '--output-na-placeholder',
    '',
    '--no-overwrites',
    '--retries',
    '3',
    '--fragment-retries',
    '3',
    '--print-to-file',
    'after_move:filepath',
    printFile,
  ];

  // ------------------------------------------------------------------ YouTube

  /// YouTube audio. [formatId] pins a specific stream from the info view;
  /// [wholePlaylist] false adds `--no-playlist` for `watch?v=…&list=…` links.
  static List<String> youtube({
    required String outputDir,
    required String printFile,
    required AudioFormatChoice format,
    String? formatId,
    bool wholePlaylist = false,
    String filenamePrefix = '',
    String? coversDir,
  }) {
    final selector =
        formatId ??
        switch (format) {
          AudioFormatChoice.best => 'bestaudio/best',
          AudioFormatChoice.m4a => 'bestaudio[ext=m4a]/bestaudio/best',
          AudioFormatChoice.opus => 'bestaudio[acodec=opus]/bestaudio/best',
          AudioFormatChoice.mp3 => 'bestaudio/best',
        };
    final convert = switch (format) {
      AudioFormatChoice.best => const <String>[],
      AudioFormatChoice.m4a => const ['--audio-format', 'm4a'],
      AudioFormatChoice.opus => const ['--audio-format', 'opus'],
      AudioFormatChoice.mp3 => const [
        '--audio-format',
        'mp3',
        '--audio-quality',
        '0',
      ],
    };
    // Cover embedding for ogg/opus needs mutagen, which the bundled Python may
    // lack; a failing post-processor would fail the whole job. Only embed
    // where ffmpeg alone can do it.
    final embedThumb =
        format == AudioFormatChoice.m4a || format == AudioFormatChoice.mp3;

    return [
      ...common(printFile: printFile),
      '-o',
      '$outputDir/%(playlist|)s/$filenamePrefix%(title)s [%(id)s].%(ext)s',
      '-f',
      selector,
      '-x',
      ...convert,
      '--embed-metadata',
      ...coverArgs(coversDir: coversDir, embed: embedThumb),
      if (!wholePlaylist) '--no-playlist' else '--yes-playlist',
    ];
  }

  /// ffmpeg options for the thumbnail: a centred square crop (album art
  /// shape; art tracks are a square picture inside a 16:9 frame), JPEG.
  static const squareCoverPpa =
      'ThumbnailsConvertor+ffmpeg_o:-c:v mjpeg -qmin 1 -qscale:v 1 '
      '-vf crop="\'if(gt(ih,iw),iw,ih)\':\'if(gt(iw,ih),ih,iw)\'"';

  /// The video thumbnail as a square JPEG cover: kept in [coversDir] as
  /// `<id>.jpg` (every format; the library shows it) and, when [embed],
  /// also written into the file (mp3 / m4a: ffmpeg can do those alone).
  static List<String> coverArgs({String? coversDir, required bool embed}) => [
    if (coversDir != null) ...[
      '--write-thumbnail',
      '-o',
      'thumbnail:$coversDir/%(id)s.%(ext)s',
    ],
    if (coversDir != null || embed) ...[
      '--convert-thumbnails',
      'jpg',
      '--ppa',
      squareCoverPpa,
    ],
    if (embed) '--embed-thumbnail',
  ];

  // --------------------------------------------------------------- SoundCloud

  /// True for `soundcloud.com/<user>` (one path segment, not a reserved page).
  static bool isSoundCloudProfile(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    const reserved = {
      'discover',
      'search',
      'stream',
      'you',
      'charts',
      'upload',
    };
    return segs.length == 1 && !reserved.contains(segs.first.toLowerCase());
  }

  /// scdl: `-a` (profile), `-t` → /tracks, `-f` → /likes, `-r` → /reposts,
  /// `-p` → /sets. Only applied to profile URLs.
  static String soundcloudUrl(String url, SoundCloudScope scope) {
    final trimmed = url.trim();
    if (!isSoundCloudProfile(trimmed) || scope.pathSuffix.isEmpty) {
      return trimmed;
    }
    final uri = Uri.parse(trimmed);
    final path = uri.path.endsWith('/')
        ? uri.path.substring(0, uri.path.length - 1)
        : uri.path;
    // Rebuild without query/fragment (tracking params break the user page).
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: '$path/${scope.pathSuffix}',
    ).toString();
  }

  /// Format-id filter that rejects 30-second Go+ preview streams.
  static const noPreviewFilter = '[format_id!*=preview]';

  /// scdl `_build_ytdl_format_specifier`, plus [noPreviewFilter].
  static String soundcloudFormat(SoundCloudOptions o) {
    var fmt = 'ba$noPreviewFilter';
    if (o.onlyMp3) fmt += '[format_id*=mp3]';
    return fmt;
  }

  static List<String> soundcloudAuth(String? token) =>
      (token == null || token.isEmpty)
      ? const []
      : ['--username', 'oauth', '--password', token];

  /// scdl `_build_ytdl_params` with the defaults scdl applies.
  static List<String> soundcloud({
    required String outputDir,
    required String printFile,
    required SoundCloudOptions options,
    String? authToken,
    String? archivePath,
  }) {
    final o = options;
    return [
      ...common(printFile: printFile),
      // scdl name_format / playlist_name_format, merged into one template:
      // playlist entries get an "NN. " prefix and land in a playlist folder.
      '-o',
      '$outputDir/%(playlist|)s/'
          '%(playlist_index&{}. |)s%(uploader)s - %(title)s.%(ext)s',
      '-f',
      soundcloudFormat(o),
      '--use-extractors',
      'soundcloud.*',
      '--extractor-args',
      o.preferOpus
          ? 'soundcloud:formats=*_aac,*_opus,*_mp3'
          : 'soundcloud:formats=*_aac,*_mp3',
      '--remux-video',
      'aac>m4a',
      '--embed-metadata',
      '--embed-thumbnail',
      if (o.albumTags) ...[
        '--parse-metadata',
        '%(playlist)s:%(meta_album)s',
        '--parse-metadata',
        '%(playlist_uploader)s:%(meta_album_artist)s',
        '--parse-metadata',
        '%(playlist_index)s:%(meta_track)s',
      ],
      if (o.artistFromTitle) ...[
        '--parse-metadata',
        r'%(title)s:(?P<meta_artist>.*?)\s+[-−–—―]\s*(?P<meta_title>.*)',
      ],
      if (o.startAt != null && o.startAt! > 1) ...[
        '--playlist-items',
        '${o.startAt}:',
      ],
      if (o.onlyNew && archivePath != null) ...[
        '--download-archive',
        archivePath,
      ],
      ...soundcloudAuth(authToken),
    ];
  }
}
