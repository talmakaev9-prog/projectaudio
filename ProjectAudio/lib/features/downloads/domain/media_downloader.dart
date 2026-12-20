/// Platform-agnostic downloader interface and models for YouTube and
/// SoundCloud audio (both run through yt-dlp).
///
/// Android: [YtDlpChannelDownloader] (youtubedl-android: bundled Python +
/// yt-dlp + ffmpeg). iOS: [UnsupportedDownloader] until an engine is chosen
/// (see QUESTIONS.md).
library;

/// Where a URL points. Drives which preset builds the yt-dlp arguments.
enum MediaSite { youtube, soundcloud, other }

MediaSite detectSite(String url) {
  final uri = Uri.tryParse(url.trim());
  final host = uri?.host.toLowerCase() ?? '';
  if (host == 'youtu.be' ||
      host == 'youtube.com' ||
      host.endsWith('.youtube.com') ||
      host == 'youtube-nocookie.com' ||
      host.endsWith('.youtube-nocookie.com')) {
    return MediaSite.youtube;
  }
  if (host == 'soundcloud.com' ||
      host.endsWith('.soundcloud.com') ||
      host == 'snd.sc' ||
      host == 'on.soundcloud.com') {
    return MediaSite.soundcloud;
  }
  return MediaSite.other;
}

/// First http(s) URL inside shared text ("Check this out https://…").
String? extractFirstUrl(String text) {
  final m = RegExp(r'https?://[^\s<>"]+').firstMatch(text);
  if (m == null) return null;
  // Strip trailing punctuation that is rarely part of a link.
  return m.group(0)!.replaceFirst(RegExp(r'[).,!?;:]+$'), '');
}

/// Output audio format for YouTube downloads.
enum AudioFormatChoice {
  /// Best audio stream, kept in its own container (usually opus / m4a).
  best('Best (original)'),
  m4a('M4A (AAC)'),
  opus('Opus'),
  mp3('MP3 (ffmpeg)');

  const AudioFormatChoice(this.label);
  final String label;

  static AudioFormatChoice fromName(String? name) => AudioFormatChoice.values
      .firstWhere((f) => f.name == name, orElse: () => AudioFormatChoice.best);
}

/// What to fetch from a SoundCloud *profile* URL (scdl's -a/-t/-f/-r/-p).
/// Ignored for track and playlist URLs.
enum SoundCloudScope {
  all('Tracks + reposts', ''),
  uploads('Uploads only', 'tracks'),
  likes('Likes', 'likes'),
  reposts('Reposts', 'reposts'),
  playlists('Playlists', 'sets');

  const SoundCloudScope(this.label, this.pathSuffix);
  final String label;

  /// Path segment appended to the profile URL (empty = profile itself).
  final String pathSuffix;
}

/// SoundCloud options, mirroring the scdl flags that make sense on a phone.
class SoundCloudOptions {
  const SoundCloudOptions({
    this.scope = SoundCloudScope.all,
    this.onlyNew = true,
    this.preferOpus = false,
    this.onlyMp3 = false,
    this.albumTags = true,
    this.artistFromTitle = false,
    this.startAt,
  });

  final SoundCloudScope scope;

  /// scdl `--download-archive`: skip tracks downloaded before.
  final bool onlyNew;

  /// scdl `--opus`: allow opus streams (otherwise AAC/MP3 only).
  final bool preferOpus;

  /// scdl `--onlymp3`.
  final bool onlyMp3;

  /// Inverse of scdl `--no-album-tag`: playlist → album/album-artist/track#.
  final bool albumTags;

  /// scdl `--extract-artist`: "Artist - Title" titles → artist tag.
  final bool artistFromTitle;

  /// scdl `-o`: start a playlist at this 1-based index.
  final int? startAt;

  SoundCloudOptions copyWith({
    SoundCloudScope? scope,
    bool? onlyNew,
    bool? preferOpus,
    bool? onlyMp3,
    bool? albumTags,
    bool? artistFromTitle,
  }) => SoundCloudOptions(
    scope: scope ?? this.scope,
    onlyNew: onlyNew ?? this.onlyNew,
    preferOpus: preferOpus ?? this.preferOpus,
    onlyMp3: onlyMp3 ?? this.onlyMp3,
    albumTags: albumTags ?? this.albumTags,
    artistFromTitle: artistFromTitle ?? this.artistFromTitle,
    startAt: startAt,
  );
}

/// One audio-only stream from yt-dlp's format list.
class AudioFormatInfo {
  const AudioFormatInfo({
    required this.formatId,
    required this.ext,
    this.acodec,
    this.abrKbps,
    this.sizeBytes,
    this.note,
  });

  final String formatId;
  final String ext;
  final String? acodec;
  final double? abrKbps;
  final int? sizeBytes;
  final String? note;

  String get label {
    final parts = <String>[
      ext,
      if (acodec != null && acodec != 'none') acodec!,
      if (abrKbps != null) '${abrKbps!.round()} kbps',
      if (note != null && note!.isNotEmpty) note!,
    ];
    return parts.join(' · ');
  }
}

/// Result of `yt-dlp -J --flat-playlist` for a URL.
class MediaInfo {
  const MediaInfo({
    required this.id,
    required this.title,
    required this.webpageUrl,
    this.uploader,
    this.duration,
    this.thumbnailUrl,
    this.isPlaylist = false,
    this.entryCount,
    this.extractor,
    this.audioFormats = const [],
  });

  final String id;
  final String title;
  final String webpageUrl;
  final String? uploader;
  final Duration? duration;
  final String? thumbnailUrl;
  final bool isPlaylist;

  /// Entries returned (capped by the info request; may be a lower bound).
  final int? entryCount;
  final String? extractor;

  /// Audio-only formats (empty for playlists).
  final List<AudioFormatInfo> audioFormats;

  /// SoundCloud Go+ track viewed without a subscription: every stream is a
  /// 30-second preview (yt-dlp tags those format ids with `preview`).
  bool get previewOnly =>
      audioFormats.isNotEmpty &&
      audioFormats.every((f) => isPreviewFormatId(f.formatId));

  static bool isPreviewFormatId(String formatId) =>
      formatId.toLowerCase().contains('preview');

  factory MediaInfo.fromYtDlpJson(Map<String, dynamic> j) {
    String? str(Object? v) =>
        (v == null || (v is String && v.isEmpty)) ? null : '$v';
    double? dbl(Object? v) => v is num ? v.toDouble() : double.tryParse('$v');
    int? integer(Object? v) => v is num ? v.toInt() : int.tryParse('$v');

    final isPlaylist = j['_type'] == 'playlist' || j['_type'] == 'multi_video';
    final entries = j['entries'];

    String? thumb = str(j['thumbnail']);
    final thumbs = j['thumbnails'];
    if (thumb == null && thumbs is List && thumbs.isNotEmpty) {
      final last = thumbs.last;
      if (last is Map) thumb = str(last['url']);
    }

    final formats = <AudioFormatInfo>[];
    final rawFormats = j['formats'];
    if (rawFormats is List) {
      for (final f in rawFormats) {
        if (f is! Map) continue;
        final vcodec = str(f['vcodec']);
        final acodec = str(f['acodec']);
        final audioOnly =
            (vcodec == null || vcodec == 'none') && acodec != 'none';
        if (!audioOnly) continue;
        final id = str(f['format_id']);
        if (id == null) continue;
        formats.add(
          AudioFormatInfo(
            formatId: id,
            ext: str(f['ext']) ?? '?',
            acodec: acodec,
            abrKbps: dbl(f['abr']) ?? dbl(f['tbr']),
            sizeBytes: integer(f['filesize']) ?? integer(f['filesize_approx']),
            note: str(f['format_note']),
          ),
        );
      }
      formats.sort((a, b) => (b.abrKbps ?? 0).compareTo(a.abrKbps ?? 0));
    }

    final durationSec = dbl(j['duration']);
    return MediaInfo(
      id: str(j['id']) ?? '',
      title: str(j['title']) ?? str(j['id']) ?? 'Untitled',
      webpageUrl: str(j['webpage_url']) ?? str(j['original_url']) ?? '',
      uploader:
          str(j['uploader']) ??
          str(j['channel']) ??
          str(j['playlist_uploader']),
      duration: durationSec == null
          ? null
          : Duration(milliseconds: (durationSec * 1000).round()),
      thumbnailUrl: thumb,
      isPlaylist: isPlaylist,
      entryCount: isPlaylist
          ? (entries is List ? entries.length : integer(j['playlist_count']))
          : null,
      extractor: str(j['extractor_key']) ?? str(j['extractor']),
      audioFormats: formats,
    );
  }
}

/// Progress event for one running job.
class DownloadProgress {
  const DownloadProgress({
    required this.jobId,
    this.percent,
    this.eta,
    this.line = '',
  });

  final String jobId;

  /// 0..100, or null when unknown (post-processing, playlist gaps).
  final double? percent;
  final Duration? eta;
  final String line;
}

/// Raw result of one yt-dlp run.
class EngineRunResult {
  const EngineRunResult({this.exitCode = 0, this.out = '', this.err = ''});
  final int exitCode;
  final String out;
  final String err;
}

enum DownloadErrorKind {
  unavailable,
  private,

  /// SoundCloud Go+ track: only a 30-second preview stream is offered.
  subscriptionRequired,
  geoBlocked,
  loginRequired,
  extractorOutdated,
  network,
  unsupportedUrl,
  cancelled,
  notSupportedOnPlatform,
  unknown,
}

class DownloadException implements Exception {
  const DownloadException(this.kind, this.message, {this.details = ''});

  final DownloadErrorKind kind;

  /// Short engine message (last yt-dlp `ERROR:` line), for the details view.
  final String message;

  /// Full yt-dlp stderr, when available (used to count per-item failures).
  final String details;

  String get displayMessage => switch (kind) {
    DownloadErrorKind.unavailable => 'This video or track is unavailable',
    DownloadErrorKind.private => 'This video or track is private',
    DownloadErrorKind.subscriptionRequired => 'SoundCloud Go+ only — just a 30-second preview is available, so it was not downloaded',
    DownloadErrorKind.geoBlocked => 'Not available in your region',
    DownloadErrorKind.loginRequired =>
      'Sign-in required (for SoundCloud, add your token in Settings)',
    DownloadErrorKind.extractorOutdated =>
      'yt-dlp could not read this page — update yt-dlp in Settings',
    DownloadErrorKind.network => 'Network error — check your connection',
    DownloadErrorKind.unsupportedUrl => 'This link is not supported',
    DownloadErrorKind.cancelled => 'Cancelled',
    DownloadErrorKind.notSupportedOnPlatform =>
      'Downloads are not available on this platform yet',
    DownloadErrorKind.unknown => 'Download failed',
  };

  bool get retryable => switch (kind) {
    DownloadErrorKind.network ||
    DownloadErrorKind.extractorOutdated ||
    DownloadErrorKind.cancelled ||
    DownloadErrorKind.loginRequired ||
    DownloadErrorKind.unknown => true,
    _ => false,
  };

  bool get suggestsUpdate => kind == DownloadErrorKind.extractorOutdated;

  @override
  String toString() => 'DownloadException(${kind.name}): $message';
}

/// Engine abstraction (the spec's `YoutubeDownloader`). Implementations only
/// *run* yt-dlp; arguments come from `YtDlpArgs`.
abstract class MediaDownloader {
  /// False on platforms without an engine (iOS for now).
  bool get isSupported;

  /// Unpacks the engine (first call can take a few seconds).
  Future<void> init();

  /// Current yt-dlp version, or null when unknown/unsupported.
  Future<String?> engineVersion();

  /// Updates yt-dlp to the latest stable release. Returns a status string.
  Future<String?> updateEngine();

  /// Runs yt-dlp for [url] with [args]. Throws [DownloadException].
  Future<EngineRunResult> run(String jobId, String url, List<String> args);

  /// Kills the yt-dlp process for [jobId]. True when a process was stopped.
  Future<bool> cancel(String jobId);

  /// Progress events for every running job.
  Stream<DownloadProgress> get progress;
}
