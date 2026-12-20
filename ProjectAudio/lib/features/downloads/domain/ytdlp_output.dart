/// Parsing of yt-dlp console output: progress lines, output file paths and
/// error classification. Pure functions so they can be unit-tested.
library;

import 'media_downloader.dart';

class YtDlpProgressLine {
  const YtDlpProgressLine({
    required this.percent,
    this.totalSize,
    this.speed,
    this.eta,
  });

  final double percent;
  final String? totalSize;
  final String? speed;
  final Duration? eta;
}

class YtDlpOutput {
  YtDlpOutput._();

  // [download]  42.3% of ~  3.21MiB at  1.20MiB/s ETA 00:02 (frag 3/10)
  // [download] 100% of    3.21MiB in 00:00:03 at 1.01MiB/s
  static final _progress = RegExp(
    r'^\[download\]\s+(\d+(?:\.\d+)?)%'
    r'(?:\s+of\s+~?\s*(\S+))?'
    r'(?:\s+in\s+\S+)?'
    r'(?:\s+at\s+(\S+))?'
    r'(?:\s+ETA\s+(\S+))?',
  );

  static YtDlpProgressLine? parseProgress(String line) {
    final m = _progress.firstMatch(line.trim());
    if (m == null) return null;
    final pct = double.tryParse(m.group(1)!);
    if (pct == null) return null;
    final speed = m.group(3);
    return YtDlpProgressLine(
      percent: pct.clamp(0, 100).toDouble(),
      totalSize: m.group(2),
      speed: (speed == null || speed.startsWith('Unknown')) ? null : speed,
      eta: parseEta(m.group(4)),
    );
  }

  /// `05`, `01:05`, `1:01:05` → Duration. `Unknown`/null → null.
  static Duration? parseEta(String? s) {
    if (s == null) return null;
    final parts = s.split(':');
    if (parts.isEmpty || parts.length > 3) return null;
    var seconds = 0;
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null) return null;
      seconds = seconds * 60 + n;
    }
    return Duration(seconds: seconds);
  }

  static final _destination = RegExp(
    r'^\[(?:download|ExtractAudio|VideoRemuxer|VideoConvertor)\]\s+Destination:\s+(.+)$',
  );
  static final _merging = RegExp(
    r'^\[Merger\]\s+Merging formats into\s+"(.+)"$',
  );
  static final _already = RegExp(
    r'^\[download\]\s+(.+?)\s+has already been downloaded',
  );

  /// File path mentioned by a destination/merge/already-downloaded line.
  static String? destination(String line) {
    final t = line.trim();
    return _destination.firstMatch(t)?.group(1) ??
        _merging.firstMatch(t)?.group(1) ??
        _already.firstMatch(t)?.group(1);
  }

  // [download] Downloading item 4 of 300   (older yt-dlp: "video 4 of 300")
  static final _item = RegExp(
    r'^\[download\]\s+Downloading (?:item|video)\s+(\d+)\s+of\s+(\d+)',
  );

  /// `(index, count)` from a playlist item counter line.
  static (int, int)? itemCounter(String line) {
    final m = _item.firstMatch(line.trim());
    if (m == null) return null;
    return (int.parse(m.group(1)!), int.parse(m.group(2)!));
  }

  /// Human-readable stage for a yt-dlp output line (null = no change).
  static String? stage(String line) {
    final t = line.trim();
    if (t.startsWith('[download] Downloading playlist')) {
      return 'Reading playlist…';
    }
    if (t.contains('has already been recorded in the archive') ||
        t.contains('has already been downloaded')) {
      return 'Already downloaded — skipped';
    }
    if (t.startsWith('[download]')) return 'Downloading';
    if (t.startsWith('[ExtractAudio]') ||
        t.startsWith('[VideoRemuxer]') ||
        t.startsWith('[VideoConvertor]') ||
        t.startsWith('[FixupM4a]') ||
        t.startsWith('[Merger]')) {
      return 'Converting';
    }
    if (t.startsWith('[Metadata]') ||
        t.startsWith('[EmbedThumbnail]') ||
        t.startsWith('[ThumbnailsConvertor]')) {
      return 'Adding tags and cover';
    }
    if (RegExp(r'^\[(youtube|soundcloud)[^\]]*\]').hasMatch(t)) {
      return 'Fetching info';
    }
    return null;
  }

  /// Contents of the `--print-to-file after_move:filepath` file.
  static List<String> parsePrintedPaths(String contents) => [
    for (final l in contents.split(RegExp(r'\r?\n')))
      if (l.trim().isNotEmpty && l.trim() != 'NA') l.trim(),
  ];

  static final _formatUnavailable = RegExp(
    r'requested format is not available',
    caseSensitive: false,
  );

  /// Number of items yt-dlp rejected because no allowed format was left.
  /// For SoundCloud jobs these are Go+ tracks that only offer a preview.
  static int countFormatUnavailable(String stderr) =>
      _formatUnavailable.allMatches(stderr).length;

  /// Maps yt-dlp stderr / exception text to a [DownloadErrorKind]. With
  /// [site] = SoundCloud, "no allowed format" means a Go+ preview-only track.
  static DownloadErrorKind classifyError(String text, {MediaSite? site}) {
    final t = text.toLowerCase();
    bool has(String s) => t.contains(s);

    if (site == MediaSite.soundcloud && _formatUnavailable.hasMatch(text)) {
      return DownloadErrorKind.subscriptionRequired;
    }

    if (has('private video') ||
        has('video is private') ||
        has('this track is private') ||
        has('playlist is private')) {
      return DownloadErrorKind.private;
    }
    if (has('not available in your country') ||
        has('geo restrict') ||
        has('geo-restrict') ||
        has('not made this video available in your country') ||
        has('blocked it in your country')) {
      return DownloadErrorKind.geoBlocked;
    }
    if (has('unsupported url')) return DownloadErrorKind.unsupportedUrl;
    if (has('sign in to confirm your age') ||
        has('login required') ||
        has('requires authentication') ||
        has('use --cookies') ||
        has('oauth token')) {
      return DownloadErrorKind.loginRequired;
    }
    if (has('video unavailable') ||
        has('is not available') ||
        has('has been removed') ||
        has('http error 404') ||
        has('does not exist')) {
      return DownloadErrorKind.unavailable;
    }
    if (has('unable to extract') ||
        has('nsig extraction failed') ||
        has('sign in to confirm you') || // "...you're not a bot"
        has('please report this issue') ||
        has('update to the latest version') ||
        has('confirm you are on the latest version') ||
        has('signature extraction failed')) {
      return DownloadErrorKind.extractorOutdated;
    }
    if (has('timed out') ||
        has('timeout') ||
        has('connection reset') ||
        has('connection refused') ||
        has('network is unreachable') ||
        has('temporary failure in name resolution') ||
        has('getaddrinfo failed') ||
        has('failed to resolve') ||
        has('unable to download webpage') ||
        has('errno 101') ||
        has('ssl')) {
      return DownloadErrorKind.network;
    }
    return DownloadErrorKind.unknown;
  }

  /// Last `ERROR:` line of [stderr] (what users want to read), or the whole
  /// trimmed text when there is none.
  static String lastErrorLine(String stderr) {
    final lines = stderr
        .split(RegExp(r'\r?\n'))
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    for (final l in lines.reversed) {
      if (l.startsWith('ERROR:')) return l;
    }
    return lines.isEmpty ? '' : lines.last;
  }
}
