/// Download queue for YouTube / SoundCloud audio. Runs one yt-dlp job at a
/// time (the engine is CPU- and memory-heavy on phones), tracks progress,
/// supports cancel/retry and indexes finished files into Local Music.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/constants.dart';
import '../../../core/net/discovery_http.dart';
import '../../../core/services/background_work.dart';
import '../../../core/services/prefs_service.dart';
import '../../../main.dart'
    show
        musicScannerProvider,
        prefsProvider,
        trackRepositoryProvider,
        secureSettingsProvider,
        storageServiceProvider;
import '../data/ytdlp_channel_downloader.dart';
import '../domain/media_downloader.dart';
import '../domain/ytdlp_args.dart';
import '../domain/ytdlp_output.dart';

// ---------------------------------------------------------------- providers

final mediaDownloaderProvider = Provider<MediaDownloader>(
  (ref) => Platform.isAndroid
      ? YtDlpChannelDownloader()
      : const UnsupportedDownloader(),
);

class DownloadDirs {
  const DownloadDirs({
    required this.youtube,
    required this.soundcloud,
    required this.temp,
  });
  final String youtube;
  final String soundcloud;
  final String temp;

  /// scdl-style archive used by "only new tracks". Kept in private storage:
  /// Android refuses non-audio files in shared music folders.
  String get soundcloudArchive => '$temp/soundcloud-archive.txt';

  /// yt-dlp works here (temp files, thumbnails); finished audio is then
  /// moved to [youtube] / [soundcloud].
  String stagingFor(String runId) => '$temp/staging/$runId';

  /// YouTube covers (`<id>.jpg`), read by the music scanner.
  String get youtubeCovers => '$temp/${AppConstants.youtubeCoversDirName}';
}

final downloadDirsProvider = FutureProvider<DownloadDirs>((ref) async {
  final storage = ref.watch(storageServiceProvider);
  return DownloadDirs(
    youtube: (await storage.youtubeDir()).path,
    soundcloud: (await storage.soundcloudDir()).path,
    temp: (await storage.cacheDir()).path,
  );
});

/// yt-dlp `--limit-rate` for the saved setting. Unset means "balanced":
/// [defaultRateLimit] leaves headroom so streaming and browsing stay
/// responsive; `none` means unlimited.
const defaultRateLimit = '2M';

String? rateLimitArg(String? setting) => switch (setting) {
  null || '' => defaultRateLimit,
  'none' => null,
  final v => v,
};

/// Called with the files of each finished job so they appear in Local Music.
/// Indexes only those files: a full library scan here (the old behaviour)
/// ran after every playlist video and blocked the UI isolate, which is what
/// stalled radio and podcast discovery during YouTube downloads.
final libraryIndexerProvider =
    Provider<Future<void> Function(List<String> files)>((ref) {
      return (files) async {
        if (files.isEmpty) return;
        await ref.read(musicScannerProvider).indexFiles(files);
      };
    });

/// Applies file moves (old → new path) to the library. Overridable in tests.
final libraryPathSyncProvider =
    Provider<Future<void> Function(Map<String, String?> changes)>((ref) {
      return (changes) async {
        if (changes.isEmpty) return;
        await ref.read(trackRepositoryProvider).syncPaths(changes);
      };
    });

/// SoundCloud OAuth token (optional; enables likes/private items).
final soundcloudTokenProvider = Provider<String>(
  (ref) => ref.watch(secureSettingsProvider).soundcloudAuthToken,
);

final mediaInfoServiceProvider = Provider<MediaInfoService>(
  (ref) => MediaInfoService(ref),
);

final downloadQueueProvider =
    NotifierProvider<DownloadQueueNotifier, List<DownloadJob>>(
      DownloadQueueNotifier.new,
    );

// ---------------------------------------------------------------- info

class MediaInfoService {
  MediaInfoService(this._ref);
  final Ref _ref;
  int _seq = 0;

  /// `yt-dlp -J --flat-playlist` for [url]. Throws [DownloadException].
  Future<MediaInfo> fetch(String url) async {
    final site = detectSite(url);
    if (site == MediaSite.other) {
      throw const DownloadException(
        DownloadErrorKind.unsupportedUrl,
        'Only YouTube and SoundCloud links are supported',
      );
    }
    final downloader = _ref.read(mediaDownloaderProvider);
    final res = await downloader.run(
      'info-${DateTime.now().microsecondsSinceEpoch}-${_seq++}',
      url.trim(),
      YtDlpArgs.info(
        site: site,
        soundcloudAuthToken: _ref.read(soundcloudTokenProvider),
      ),
    );
    final out = res.out.trim();
    final start = out.indexOf('{');
    if (start < 0) {
      throw DownloadException(
        YtDlpOutput.classifyError(res.err, site: site),
        YtDlpOutput.lastErrorLine(
          res.err.isEmpty ? 'No info returned' : res.err,
        ),
      );
    }
    try {
      final json = jsonDecode(out.substring(start)) as Map<String, dynamic>;
      return MediaInfo.fromYtDlpJson(json);
    } on FormatException catch (e) {
      throw DownloadException(DownloadErrorKind.unknown, 'Bad info JSON: $e');
    }
  }
}

// ---------------------------------------------------------------- jobs

enum JobStatus { queued, running, paused, completed, failed, cancelled }

enum ItemOutcome { saved, failed, skipped }

/// Result for one video of a playlist (or one item of a SoundCloud set).
class ItemResult {
  const ItemResult(
    this.index,
    this.title,
    this.outcome, [
    this.message,
    this.entry,
  ]);
  final int index;
  final String title;
  final ItemOutcome outcome;
  final String? message;

  /// The playlist entry, so failed / skipped items can be retried.
  final PlaylistEntry? entry;

  /// Worth retrying: failed, or skipped for a reason other than "already
  /// there" / "removed from YouTube".
  bool get retryable =>
      entry != null &&
      (outcome == ItemOutcome.failed ||
          (outcome == ItemOutcome.skipped &&
              !(message ?? '').startsWith('Already') &&
              !(message ?? '').startsWith('Removed')));
}

/// One entry of a flat playlist listing.
class PlaylistEntry {
  const PlaylistEntry({
    required this.id,
    required this.url,
    required this.title,
  });
  final String id;
  final String url;
  final String title;

  /// YouTube marks removed entries with these placeholder titles.
  bool get unavailable =>
      title == '[Deleted video]' || title == '[Private video]';
}

/// Parses `yt-dlp -J --flat-playlist` output into a title + entries.
({String title, List<PlaylistEntry> entries}) parsePlaylistListing(String out) {
  final start = out.indexOf('{');
  if (start < 0) return (title: '', entries: const []);
  final json = jsonDecode(out.substring(start));
  if (json is! Map) return (title: '', entries: const []);
  final entries = <PlaylistEntry>[];
  final raw = json['entries'];
  if (raw is List) {
    for (final e in raw) {
      if (e is! Map) continue;
      final id = '${e['id'] ?? ''}';
      if (id.isEmpty) continue;
      final url = e['url'] is String && (e['url'] as String).startsWith('http')
          ? e['url'] as String
          : 'https://www.youtube.com/watch?v=$id';
      entries.add(
        PlaylistEntry(id: id, url: url, title: '${e['title'] ?? id}'),
      );
    }
  }
  return (title: '${json['title'] ?? ''}', entries: entries);
}

class DownloadJob {
  const DownloadJob({
    required this.id,
    required this.url,
    required this.site,
    required this.title,
    this.thumbnailUrl,
    this.format = AudioFormatChoice.best,
    this.formatId,
    this.wholePlaylist = false,
    this.scOptions = const SoundCloudOptions(),
    this.status = JobStatus.queued,
    this.percent,
    this.eta,
    this.lastLine = '',
    this.error,
    this.files = const [],
    this.skippedPreviewOnly = 0,
    this.outputDir,
    this.stage,
    this.itemIndex,
    this.itemCount,
    this.itemTitle,
    this.itemPercent,
    this.speed,
    this.totalSize,
    this.items = const [],
    this.entries,
    this.playlistTitle,
    this.syncId,
  });

  final String id;
  final String url;
  final MediaSite site;
  final String title;
  final String? thumbnailUrl;
  final AudioFormatChoice format;
  final String? formatId;
  final bool wholePlaylist;
  final SoundCloudOptions scOptions;

  final JobStatus status;

  /// Overall progress 0..100 (whole playlist for playlist jobs).
  final double? percent;
  final Duration? eta;
  final String lastLine;
  final DownloadException? error;
  final List<String> files;

  /// SoundCloud Go+ tracks skipped because only a 30-second preview exists.
  final int skippedPreviewOnly;

  /// Folder the finished files go to.
  final String? outputDir;

  /// "Reading playlist…", "Downloading", "Converting", …
  final String? stage;

  /// 1-based position in the playlist and its size, when known.
  final int? itemIndex;
  final int? itemCount;
  final String? itemTitle;

  /// Progress of the current file only.
  final double? itemPercent;
  final String? speed;
  final String? totalSize;

  /// Per-item outcomes (failed / skipped items carry the reason).
  final List<ItemResult> items;

  /// Explicit videos to fetch (a "Retry failed" job) instead of listing
  /// the playlist again.
  final List<PlaylistEntry>? entries;

  /// Folder name to reuse (retry jobs save next to the original files).
  final String? playlistTitle;

  /// Saved-playlist id when this job is a playlist sync.
  final String? syncId;

  int get retryableCount => items.where((i) => i.retryable).length;

  bool get isFinished =>
      status == JobStatus.completed ||
      status == JobStatus.failed ||
      status == JobStatus.cancelled;

  int count(ItemOutcome o) => items.where((i) => i.outcome == o).length;

  DownloadJob copyWith({
    JobStatus? status,
    double? Function()? percent,
    Duration? Function()? eta,
    String? lastLine,
    DownloadException? Function()? error,
    List<String>? files,
    int? skippedPreviewOnly,
    String? Function()? outputDir,
    String? Function()? stage,
    int? Function()? itemIndex,
    int? Function()? itemCount,
    String? Function()? itemTitle,
    double? Function()? itemPercent,
    String? Function()? speed,
    String? Function()? totalSize,
    List<ItemResult>? items,
  }) => DownloadJob(
    id: id,
    url: url,
    site: site,
    title: title,
    thumbnailUrl: thumbnailUrl,
    format: format,
    formatId: formatId,
    wholePlaylist: wholePlaylist,
    scOptions: scOptions,
    status: status ?? this.status,
    percent: percent != null ? percent() : this.percent,
    eta: eta != null ? eta() : this.eta,
    lastLine: lastLine ?? this.lastLine,
    error: error != null ? error() : this.error,
    files: files ?? this.files,
    skippedPreviewOnly: skippedPreviewOnly ?? this.skippedPreviewOnly,
    outputDir: outputDir != null ? outputDir() : this.outputDir,
    stage: stage != null ? stage() : this.stage,
    itemIndex: itemIndex != null ? itemIndex() : this.itemIndex,
    itemCount: itemCount != null ? itemCount() : this.itemCount,
    itemTitle: itemTitle != null ? itemTitle() : this.itemTitle,
    itemPercent: itemPercent != null ? itemPercent() : this.itemPercent,
    speed: speed != null ? speed() : this.speed,
    totalSize: totalSize != null ? totalSize() : this.totalSize,
    items: items ?? this.items,
    entries: entries,
    playlistTitle: playlistTitle,
    syncId: syncId,
  );
}

/// Builds the engine URL + arguments for [job]. Pure; unit-tested.
/// [outputDir] is the staging folder yt-dlp writes into.
({String url, List<String> args}) buildDownloadCommand(
  DownloadJob job,
  DownloadDirs dirs, {
  required String printFile,
  required String outputDir,
  String? soundcloudToken,
}) {
  switch (job.site) {
    case MediaSite.soundcloud:
      return (
        url: YtDlpArgs.soundcloudUrl(job.url, job.scOptions.scope),
        args: YtDlpArgs.soundcloud(
          outputDir: outputDir,
          printFile: printFile,
          options: job.scOptions,
          authToken: soundcloudToken,
          archivePath: dirs.soundcloudArchive,
        ),
      );
    case MediaSite.youtube:
    case MediaSite.other:
      return (
        url: job.url.trim(),
        args: YtDlpArgs.youtube(
          outputDir: outputDir,
          printFile: printFile,
          format: job.format,
          formatId: job.formatId,
          wholePlaylist: job.wholePlaylist,
          coversDir: dirs.youtubeCovers,
        ),
      );
  }
}

/// Video ids of files already in [dir] (names end in `[id].ext`).
Set<String> existingVideoIds(String dir) {
  final d = Directory(dir);
  if (!d.existsSync()) return const {};
  final re = RegExp(r'\[([A-Za-z0-9_-]{6,})\]\.[A-Za-z0-9]+$');
  final ids = <String>{};
  try {
    // Recursive: older builds nested playlists as "<name>/<name>/".
    for (final f in d.listSync(recursive: true).whereType<File>()) {
      final m = re.firstMatch(p.basename(f.path));
      if (m != null) ids.add(m.group(1)!);
    }
  } catch (_) {}
  return ids;
}

/// Older builds saved playlists into "<dir>/<name>/<name>/". Moves those
/// files up into "<dir>/<name>/" (never overwriting) and returns old → new
/// paths so the library can follow.
Future<Map<String, String?>> flattenNestedPlaylistFolder(String folder) async {
  final nested = Directory(p.join(folder, p.basename(folder)));
  final changes = <String, String?>{};
  if (!nested.existsSync()) return changes;
  try {
    for (final f in nested.listSync().whereType<File>()) {
      var target = p.join(folder, p.basename(f.path));
      if (File(target).existsSync()) {
        // Same video already there: the nested one is a duplicate.
        continue;
      }
      try {
        await f.rename(target);
        changes[f.path] = target;
      } catch (_) {}
    }
    if (nested.listSync().isEmpty) await nested.delete();
  } catch (_) {}
  return changes;
}

/// Moves finished files from [staging] into [finalDir], keeping sub-folders
/// (playlist folders) and never overwriting. Paths outside [staging] or
/// missing on disk are returned unchanged.
Future<List<String>> moveIntoPlace(
  List<String> files,
  String staging,
  String finalDir,
) async {
  final out = <String>[];
  for (final src in files) {
    final f = File(src);
    if (!p.isWithin(staging, src) ||
        !f.existsSync() ||
        p.equals(staging, finalDir)) {
      out.add(src);
      continue;
    }
    var target = p.join(finalDir, p.relative(src, from: staging));
    await Directory(p.dirname(target)).create(recursive: true);
    if (File(target).existsSync()) {
      final base = p.basenameWithoutExtension(target);
      final ext = p.extension(target);
      var i = 1;
      while (File(p.join(p.dirname(target), '$base ($i)$ext')).existsSync()) {
        i++;
      }
      target = p.join(p.dirname(target), '$base ($i)$ext');
    }
    try {
      try {
        await f.rename(target);
      } on FileSystemException {
        // Different volume (private storage → shared folder).
        await f.copy(target);
        await f.delete();
      }
      out.add(target);
    } catch (_) {
      out.add(src); // left in staging; the caller keeps the folder
    }
  }
  return out;
}

class DownloadQueueNotifier extends Notifier<List<DownloadJob>> {
  StreamSubscription<DownloadProgress>? _sub;
  bool _pumping = false;
  int _seq = 0;

  /// yt-dlp prints a progress line many times a second. Each line used to
  /// replace [state] (rebuilding every listener) and push a notification
  /// update over a platform channel. Lines are now folded into [_pending]
  /// and published at most every [progressInterval]; the notification is
  /// refreshed at most every [_notifyInterval].
  @visibleForTesting
  static Duration progressInterval = const Duration(milliseconds: 250);
  static const _notifyInterval = Duration(seconds: 1);
  final Map<String, DownloadJob> _pending = {};
  Timer? _progressTimer;
  Timer? _notifyTimer;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// Engine run id → job id (playlist jobs use one run per video).
  final _runToJob = <String, String>{};

  /// Job id → the engine run currently working for it.
  final _activeRun = <String, String>{};
  final _cancelRequested = <String>{};
  final _pauseRequested = <String>{};

  /// Set after the one automatic "update yt-dlp and retry" of this session.
  bool _updatedAfterFailure = false;

  @override
  List<DownloadJob> build() {
    final downloader = ref.watch(mediaDownloaderProvider);
    _sub = downloader.progress.listen(_onProgress, onError: (_) {});
    ref.onDispose(() {
      _sub?.cancel();
      _progressTimer?.cancel();
      _notifyTimer?.cancel();
    });
    return const [];
  }

  DownloadJob? byId(String id) {
    final pending = _pending[id];
    if (pending != null) return pending;
    for (final j in state) {
      if (j.id == id) return j;
    }
    return null;
  }

  /// Adds a job and starts the queue. Returns the job id.
  String enqueue({
    required String url,
    required String title,
    String? thumbnailUrl,
    AudioFormatChoice format = AudioFormatChoice.best,
    String? formatId,
    bool wholePlaylist = false,
    SoundCloudOptions scOptions = const SoundCloudOptions(),
    List<PlaylistEntry>? entries,
    String? playlistTitle,
    String? syncId,
  }) {
    final id = 'dl-${DateTime.now().millisecondsSinceEpoch}-${_seq++}';
    state = [
      ...state,
      DownloadJob(
        id: id,
        url: url.trim(),
        site: detectSite(url),
        title: title,
        thumbnailUrl: thumbnailUrl,
        format: format,
        formatId: formatId,
        wholePlaylist: wholePlaylist || entries != null,
        scOptions: scOptions,
        entries: entries,
        playlistTitle: playlistTitle,
        syncId: syncId,
      ),
    ];
    unawaited(_pump());
    return id;
  }

  Future<void> cancel(String id) async {
    final job = byId(id);
    if (job == null || job.isFinished) return;
    if (job.status == JobStatus.queued || job.status == JobStatus.paused) {
      _update(
        id,
        (j) => j.copyWith(
          status: JobStatus.cancelled,
          error: () => const DownloadException(
            DownloadErrorKind.cancelled,
            'Cancelled before start',
          ),
        ),
      );
      return;
    }
    // Running: killing the process makes run() throw `cancelled`.
    _cancelRequested.add(id);
    await ref.read(mediaDownloaderProvider).cancel(_activeRun[id] ?? id);
  }

  /// Pauses a job. A running playlist stops the current video and resumes
  /// later from where it was (finished videos are skipped).
  Future<void> pause(String id) async {
    final job = byId(id);
    if (job == null) return;
    if (job.status == JobStatus.queued) {
      _update(id, (j) => j.copyWith(status: JobStatus.paused));
    } else if (job.status == JobStatus.running) {
      _pauseRequested.add(id);
      _update(id, (j) => j.copyWith(stage: () => 'Pausing…'));
      await ref.read(mediaDownloaderProvider).cancel(_activeRun[id] ?? id);
    }
  }

  void resume(String id) {
    final job = byId(id);
    if (job == null || job.status != JobStatus.paused) return;
    _update(
      id,
      (j) => j.copyWith(
        status: JobStatus.queued,
        stage: () => null,
        error: () => null,
      ),
    );
    unawaited(_pump());
  }

  Future<void> pauseAll() async {
    for (final j in [...state]) {
      if (j.status == JobStatus.queued || j.status == JobStatus.running) {
        await pause(j.id);
      }
    }
  }

  void resumeAll() {
    for (final j in [...state]) {
      if (j.status == JobStatus.paused) resume(j.id);
    }
  }

  /// New job with only the failed / skipped videos of [id]. Returns its id.
  String? retryFailed(String id) {
    final job = byId(id);
    if (job == null) return null;
    final entries = [
      for (final i in job.items)
        if (i.retryable) i.entry!,
    ];
    if (entries.isEmpty) return null;
    return enqueue(
      url: job.url,
      title: '${job.title} — retry ${entries.length}',
      thumbnailUrl: job.thumbnailUrl,
      format: job.format,
      entries: entries,
      playlistTitle: job.playlistTitle ?? job.title,
    );
  }

  void retry(String id) {
    final job = byId(id);
    if (job == null ||
        (job.status != JobStatus.failed &&
            job.status != JobStatus.cancelled &&
            job.status != JobStatus.paused)) {
      return;
    }
    _update(
      id,
      (j) => j.copyWith(
        status: JobStatus.queued,
        percent: () => null,
        eta: () => null,
        error: () => null,
        lastLine: '',
        skippedPreviewOnly: 0,
        stage: () => null,
        itemIndex: () => null,
        itemCount: () => null,
        itemTitle: () => null,
        itemPercent: () => null,
        speed: () => null,
        totalSize: () => null,
        items: const [],
        files: const [],
      ),
    );
    unawaited(_pump());
  }

  void remove(String id) {
    state = [
      for (final j in state)
        if (j.id != id || j.status == JobStatus.running) j,
    ];
  }

  void clearFinished() {
    state = [
      for (final j in state)
        if (!j.isFinished) j,
    ];
  }

  // ------------------------------------------------------------ telemetry

  void _onProgress(DownloadProgress ev) {
    final jobId = _runToJob[ev.jobId] ?? ev.jobId;
    final job = byId(jobId); // includes progress not yet published
    if (job == null || job.status != JobStatus.running) return;
    final line = ev.line.trim();
    final parsed = YtDlpOutput.parseProgress(line);
    final counter = YtDlpOutput.itemCounter(line);
    final stage = YtDlpOutput.stage(line);
    final dest = YtDlpOutput.destination(line);

    _queueProgress(job, (j) {
      var index = j.itemIndex, count = j.itemCount;
      var itemTitle = j.itemTitle;
      var itemPct = j.itemPercent;
      if (counter != null && !_isPlaylistJob(j)) {
        (index, count) = counter;
        itemPct = null;
      }
      if (dest != null && !_isPlaylistJob(j)) {
        itemTitle = _titleFromPath(dest);
      }
      final pct = parsed?.percent ?? ev.percent;
      if (pct != null && (parsed != null || line.startsWith('[download]'))) {
        itemPct = pct;
      }
      return j.copyWith(
        lastLine: line.isEmpty ? j.lastLine : line,
        stage: () => stage ?? j.stage,
        itemIndex: () => index,
        itemCount: () => count,
        itemTitle: () => itemTitle,
        itemPercent: () => itemPct,
        speed: () => parsed?.speed ?? (parsed != null ? null : j.speed),
        totalSize: () => parsed?.totalSize ?? j.totalSize,
        eta: () => parsed?.eta ?? ev.eta,
        percent: () => _overall(index, count, itemPct) ?? j.percent,
      );
    });
  }

  static bool _isPlaylistJob(DownloadJob j) =>
      j.site == MediaSite.youtube && j.wholePlaylist;

  /// Whole-job percentage from the item position and the item's progress.
  static double? _overall(int? index, int? count, double? itemPct) {
    if (count != null && count > 0 && index != null) {
      final done = (index - 1) + (itemPct ?? 0) / 100;
      return (done / count * 100).clamp(0, 100).toDouble();
    }
    return itemPct;
  }

  static String _titleFromPath(String path) {
    var name = p.basenameWithoutExtension(path);
    // Drop "[videoId]" and ".f251" style suffixes.
    name = name.replaceAll(RegExp(r'\s*\[[A-Za-z0-9_-]{6,}\]$'), '');
    name = name.replaceAll(RegExp(r'\.f\d+$'), '');
    return name;
  }

  /// Folds a telemetry update into [_pending]; [_flushProgress] publishes
  /// it on the next tick of the throttle.
  void _queueProgress(DownloadJob job, DownloadJob Function(DownloadJob) f) {
    _pending[job.id] = f(job);
    _progressTimer ??= Timer(progressInterval, _flushProgress);
  }

  void _flushProgress() {
    _progressTimer?.cancel();
    _progressTimer = null;
    if (_pending.isEmpty) return;
    final pending = Map.of(_pending);
    _pending.clear();
    state = [
      for (final j in state)
        // A job that stopped running meanwhile keeps its newer status.
        if (pending[j.id] case final p? when j.status == JobStatus.running)
          p
        else
          j,
    ];
    _reportBackground();
  }

  void _update(String id, DownloadJob Function(DownloadJob) f) {
    // Publish queued telemetry first so [f] sees the newest values and
    // a status change is never overwritten by an older progress line.
    _flushProgress();
    state = [for (final j in state) j.id == id ? f(j) : j];
    _reportBackground();
  }

  /// Mirrors the running job into the foreground-service notification that
  /// keeps the app alive while it downloads in the background.
  void _reportBackground() {
    final wait = _notifyInterval - DateTime.now().difference(_lastNotify);
    if (wait > Duration.zero) {
      _notifyTimer ??= Timer(wait, () {
        _notifyTimer = null;
        _reportBackground();
      });
      return;
    }
    _lastNotify = DateTime.now();
    DownloadJob? running;
    var queued = 0;
    for (final j in state) {
      if (j.status == JobStatus.running) running ??= j;
      if (j.status == JobStatus.queued) queued++;
    }
    final job = running;
    if (job == null) return;
    final unit = job.site == MediaSite.soundcloud ? 'Track' : 'Video';
    final text = [
      if (job.itemIndex != null && job.itemCount != null)
        '$unit ${job.itemIndex} of ${job.itemCount}',
      if (job.itemTitle != null) job.itemTitle!,
      if (job.itemPercent != null) '${job.itemPercent!.toStringAsFixed(0)}%',
      if (job.speed != null) job.speed!,
      if (queued > 0) '$queued more queued',
    ].join(' · ');
    ref
        .read(backgroundWorkProvider)
        .set(
          'downloads',
          title: 'Downloading ${job.title}',
          text: text.isEmpty ? (job.stage ?? 'Starting…') : text,
          progress: job.percent,
        );
  }

  // ------------------------------------------------------------ running

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (true) {
        DownloadJob? next;
        for (final j in state) {
          if (j.status == JobStatus.queued) {
            next = j;
            break;
          }
        }
        if (next == null) break;
        await _run(next);
      }
    } finally {
      _pumping = false;
      unawaited(ref.read(backgroundWorkProvider).clear('downloads'));
    }
  }

  Future<void> _run(DownloadJob job) async {
    _cancelRequested.remove(job.id);
    _pauseRequested.remove(job.id);
    _update(
      job.id,
      (j) => j.copyWith(
        status: JobStatus.running,
        percent: () => null,
        eta: () => null,
        error: () => null,
        stage: () => 'Starting',
      ),
    );
    try {
      final dirs = await ref.read(downloadDirsProvider.future);
      final finalDir = job.site == MediaSite.soundcloud
          ? dirs.soundcloud
          : dirs.youtube;
      _update(job.id, (j) => j.copyWith(outputDir: () => finalDir));
      if (_isPlaylistJob(job)) {
        await _runPlaylist(job, dirs, finalDir);
      } else {
        await _runSingle(job, dirs, finalDir);
      }
    } catch (e) {
      _update(
        job.id,
        (j) => j.copyWith(
          status: JobStatus.failed,
          stage: () => null,
          error: () => e is DownloadException
              ? e
              : DownloadException(DownloadErrorKind.unknown, '$e'),
        ),
      );
    } finally {
      _activeRun.remove(job.id);
      _runToJob.removeWhere((_, v) => v == job.id);
    }
  }

  /// One engine run for [url]; returns the finished files (moved into
  /// [finalDir]). Throws [DownloadException]; partial files of a failed run
  /// are attached to [onPartial].
  Future<List<String>> _engineRun({
    required String jobId,
    required String runId,
    required String url,
    required List<String> Function(String printFile, String staging) args,
    required DownloadDirs dirs,
    required String finalDir,
    void Function(List<String> files)? onPartial,
  }) async {
    final staging = dirs.stagingFor(runId);
    final printFile = File('${dirs.temp}/ytdlp_$runId.txt');
    _runToJob[runId] = jobId;
    _activeRun[jobId] = runId;
    var kept = <String>[];
    try {
      await Directory(staging).create(recursive: true);
      // Someone is browsing radio / podcasts right now: let their requests
      // finish first (bounded, so downloads never starve).
      await ref.read(networkPriorityProvider).waitForQuiet();
      final limit = rateLimitArg(_setting(PrefsService.kYtRateLimit));
      final runArgs = [
        ...args(printFile.path, staging),
        if (limit != null) ...['--limit-rate', limit],
      ];
      final downloader = ref.read(mediaDownloaderProvider);
      try {
        await downloader.run(runId, url, runArgs);
      } on DownloadException catch (e) {
        // A site change often breaks yt-dlp: update once per app session,
        // then retry this run once.
        if (_updatedAfterFailure ||
            e.kind != DownloadErrorKind.extractorOutdated) {
          rethrow;
        }
        _updatedAfterFailure = true;
        try {
          await downloader.updateEngine();
        } catch (_) {
          throw e;
        }
        if (_cancelRequested.contains(jobId) ||
            _pauseRequested.contains(jobId)) {
          throw const DownloadException(
            DownloadErrorKind.cancelled,
            'Cancelled',
          );
        }
        await downloader.run(runId, url, runArgs);
      }
      final printed = printFile.existsSync()
          ? YtDlpOutput.parsePrintedPaths(await printFile.readAsString())
          : const <String>[];
      return kept = await moveIntoPlace(printed, staging, finalDir);
    } on DownloadException catch (e) {
      if (e.kind != DownloadErrorKind.cancelled && printFile.existsSync()) {
        final printed = YtDlpOutput.parsePrintedPaths(
          await printFile.readAsString(),
        );
        onPartial?.call(kept = await moveIntoPlace(printed, staging, finalDir));
      }
      rethrow;
    } finally {
      _runToJob.remove(runId);
      try {
        if (printFile.existsSync()) printFile.deleteSync();
        // Keep the folder if a finished file could not be moved out of it.
        final st = Directory(staging);
        if (st.existsSync() && !kept.any((f) => p.isWithin(staging, f))) {
          st.deleteSync(recursive: true);
        }
      } catch (_) {}
    }
  }

  Future<void> _index(List<String> files) async {
    if (files.isEmpty) return;
    try {
      await ref.read(libraryIndexerProvider)(files);
    } catch (_) {
      // Indexing is best-effort; a manual rescan picks the files up.
    }
  }

  /// A single video, a SoundCloud track/set/profile, or a YouTube link the
  /// user did not ask to expand: one engine run.
  Future<void> _runSingle(
    DownloadJob job,
    DownloadDirs dirs,
    String finalDir,
  ) async {
    var partial = const <String>[];
    try {
      final files = await _engineRun(
        jobId: job.id,
        runId: job.id,
        url: job.site == MediaSite.soundcloud
            ? YtDlpArgs.soundcloudUrl(job.url, job.scOptions.scope)
            : job.url.trim(),
        args: (printFile, staging) => buildDownloadCommand(
          job,
          dirs,
          printFile: printFile,
          outputDir: staging,
          soundcloudToken: ref.read(soundcloudTokenProvider),
        ).args,
        dirs: dirs,
        finalDir: finalDir,
        onPartial: (f) => partial = f,
      );
      final last = byId(job.id)?.lastLine ?? '';
      if (files.isEmpty) {
        // yt-dlp exited cleanly but saved nothing: never report "100 %".
        final already = (byId(job.id)?.stage ?? '').startsWith('Already');
        _update(
          job.id,
          (j) => j.copyWith(
            status: already ? JobStatus.completed : JobStatus.failed,
            stage: () => null,
            itemPercent: () => null,
            error: () => already
                ? null
                : DownloadException(
                    DownloadErrorKind.unknown,
                    'yt-dlp finished without saving an audio file'
                    '${last.isEmpty ? '' : ' (last output: $last)'}',
                  ),
          ),
        );
        return;
      }
      _update(
        job.id,
        (j) => j.copyWith(
          status: JobStatus.completed,
          percent: () => 100,
          itemPercent: () => 100,
          eta: () => null,
          speed: () => null,
          stage: () => null,
          files: files,
        ),
      );
      await _index(files);
    } on DownloadException catch (raw) {
      final skipped =
          job.site == MediaSite.soundcloud &&
              raw.kind != DownloadErrorKind.cancelled
          ? YtDlpOutput.countFormatUnavailable(
              raw.details.isEmpty ? raw.message : raw.details,
            )
          : 0;
      final e = skipped > 0
          ? DownloadException(
              DownloadErrorKind.subscriptionRequired,
              raw.message,
              details: raw.details,
            )
          : raw;
      // Sets: yt-dlp skips failing items and exits non-zero at the end.
      // Whatever did download is kept, indexed and reported as partial.
      final failedLines = _errorLines(
        e.details.isEmpty ? e.message : e.details,
      );
      final paused =
          e.kind == DownloadErrorKind.cancelled &&
          _pauseRequested.remove(job.id);
      _update(
        job.id,
        (j) => j.copyWith(
          status: paused
              ? JobStatus.paused
              : e.kind == DownloadErrorKind.cancelled
              ? JobStatus.cancelled
              : partial.isNotEmpty
              ? JobStatus.completed
              : JobStatus.failed,
          stage: () => paused ? 'Paused' : null,
          speed: () => null,
          eta: () => null,
          error: () => paused ? null : e,
          files: partial,
          skippedPreviewOnly: skipped,
          items: [
            for (var i = 0; i < failedLines.length; i++)
              ItemResult(
                i + 1,
                failedLines[i].$1,
                ItemOutcome.failed,
                failedLines[i].$2,
              ),
          ],
        ),
      );
      await _index(partial);
    }
  }

  /// `ERROR: [youtube] abc: Video unavailable` → ("abc", "Video unavailable").
  static List<(String, String)> _errorLines(String stderr) {
    final out = <(String, String)>[];
    final re = RegExp(r'^ERROR:\s*(?:\[[^\]]+\]\s*)?([^:]+):\s*(.+)$');
    for (final l in stderr.split(RegExp(r'\r?\n'))) {
      final m = re.firstMatch(l.trim());
      if (m != null) out.add((m.group(1)!.trim(), m.group(2)!.trim()));
    }
    return out;
  }

  /// A download setting (speed limit, delay); null when unset or prefs
  /// are unavailable (tests).
  String? _setting(String key) {
    try {
      return ref.read(prefsProvider).getString(key);
    } catch (_) {
      return null;
    }
  }

  /// Waits [d] unless the job is cancelled / paused meanwhile.
  Future<bool> _waitUnlessStopped(String jobId, Duration d) async {
    final end = DateTime.now().add(d);
    while (DateTime.now().isBefore(end)) {
      if (_cancelRequested.contains(jobId) || _pauseRequested.contains(jobId)) {
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return true;
  }

  static bool _isRateLimited(DownloadException e) {
    final t = '${e.message}\n${e.details}'.toLowerCase();
    return t.contains('429') ||
        t.contains('too many requests') ||
        t.contains('rate-limit') ||
        t.contains('rate limit') ||
        t.contains('not a bot');
  }

  /// YouTube playlist: list every entry (or use the job's explicit entries
  /// for "Retry failed"), then download them one by one so each video has
  /// its own progress, result and error message.
  Future<void> _runPlaylist(
    DownloadJob job,
    DownloadDirs dirs,
    String finalDir,
  ) async {
    var entries = job.entries ?? const <PlaylistEntry>[];
    var title = job.playlistTitle ?? '';
    if (job.entries == null) {
      _update(job.id, (j) => j.copyWith(stage: () => 'Reading playlist…'));
      final listRunId = '${job.id}-list';
      _runToJob[listRunId] = job.id;
      _activeRun[job.id] = listRunId;
      final EngineRunResult listing;
      try {
        listing = await ref
            .read(mediaDownloaderProvider)
            .run(listRunId, job.url.trim(), YtDlpArgs.playlistListing());
      } on DownloadException catch (e) {
        final paused =
            e.kind == DownloadErrorKind.cancelled &&
            _pauseRequested.remove(job.id);
        _update(
          job.id,
          (j) => j.copyWith(
            status: paused
                ? JobStatus.paused
                : e.kind == DownloadErrorKind.cancelled
                ? JobStatus.cancelled
                : JobStatus.failed,
            stage: () => paused ? 'Paused' : null,
            error: () => paused ? null : e,
          ),
        );
        return;
      } finally {
        _runToJob.remove(listRunId);
      }
      final parsed = parsePlaylistListing(listing.out);
      entries = parsed.entries;
      if (title.isEmpty) title = parsed.title;
    }
    if (entries.isEmpty) {
      _update(
        job.id,
        (j) => j.copyWith(
          status: JobStatus.failed,
          stage: () => null,
          error: () => const DownloadException(
            DownloadErrorKind.unavailable,
            'The playlist is empty, private or could not be read',
          ),
        ),
      );
      return;
    }
    final folder = _folderName(title.isEmpty ? job.title : title);
    final width = '${entries.length}'.length;
    final results = <ItemResult>[];
    final files = <String>[];
    // Retry / resume / sync: videos already saved in the playlist folder
    // (file names end in "[videoId].ext") are skipped.
    final moved = await flattenNestedPlaylistFolder(p.join(finalDir, folder));
    if (moved.isNotEmpty) {
      try {
        await ref.read(libraryPathSyncProvider)(moved);
      } catch (_) {}
    }
    final existing = existingVideoIds(p.join(finalDir, folder));
    final delay =
        int.tryParse(_setting(PrefsService.kYtItemDelaySeconds) ?? '') ?? 0;
    var stoppedBy = ''; // '', 'cancel', 'pause'

    for (var i = 0; i < entries.length; i++) {
      if (_cancelRequested.contains(job.id)) {
        stoppedBy = 'cancel';
        break;
      }
      if (_pauseRequested.contains(job.id)) {
        stoppedBy = 'pause';
        break;
      }
      final entry = entries[i];
      final n = i + 1;
      _update(
        job.id,
        (j) => j.copyWith(
          itemIndex: () => n,
          itemCount: () => entries.length,
          itemTitle: () => entry.title,
          itemPercent: () => null,
          speed: () => null,
          totalSize: () => null,
          eta: () => null,
          stage: () => 'Fetching info',
          percent: () => _overall(n, entries.length, 0),
        ),
      );
      if (existing.contains(entry.id)) {
        results.add(
          ItemResult(
            n,
            entry.title,
            ItemOutcome.skipped,
            'Already downloaded',
            entry,
          ),
        );
        _update(job.id, (j) => j.copyWith(items: [...results]));
        continue;
      }
      if (entry.unavailable) {
        results.add(
          ItemResult(
            n,
            entry.title,
            ItemOutcome.skipped,
            'Removed or private on YouTube',
            entry,
          ),
        );
        _update(job.id, (j) => j.copyWith(items: [...results]));
        continue;
      }

      // Up to two attempts: the second one after a rate-limit pause.
      for (var attempt = 1; attempt <= 2; attempt++) {
        try {
          final saved = await _engineRun(
            jobId: job.id,
            runId: '${job.id}-$n${attempt > 1 ? '-r' : ''}',
            url: entry.url,
            args: (printFile, staging) => YtDlpArgs.youtube(
              outputDir: p.join(staging, folder),
              printFile: printFile,
              format: job.format,
              wholePlaylist: false,
              filenamePrefix: '${'$n'.padLeft(width, '0')} - ',
              coversDir: dirs.youtubeCovers,
            ),
            dirs: dirs,
            // Staging already contains "<folder>/…": move relative to the
            // output root, or the playlist folder ends up nested twice.
            finalDir: finalDir,
          );
          if (saved.isEmpty) {
            final already = (byId(job.id)?.stage ?? '').startsWith('Already');
            results.add(
              ItemResult(
                n,
                entry.title,
                ItemOutcome.skipped,
                already ? 'Already downloaded' : 'Nothing was saved',
                entry,
              ),
            );
          } else {
            files.addAll(saved);
            results.add(
              ItemResult(n, entry.title, ItemOutcome.saved, null, entry),
            );
            await _index(saved);
          }
          break;
        } on DownloadException catch (e) {
          if (e.kind == DownloadErrorKind.cancelled ||
              _cancelRequested.contains(job.id) ||
              _pauseRequested.contains(job.id)) {
            stoppedBy = _pauseRequested.contains(job.id) ? 'pause' : 'cancel';
            break;
          }
          if (attempt == 1 && _isRateLimited(e)) {
            _update(
              job.id,
              (j) => j.copyWith(
                stage: () => 'YouTube is rate-limiting — waiting 60 s',
              ),
            );
            if (await _waitUnlessStopped(job.id, const Duration(seconds: 60))) {
              continue; // second attempt
            }
            stoppedBy = _pauseRequested.contains(job.id) ? 'pause' : 'cancel';
            break;
          }
          results.add(
            ItemResult(
              n,
              entry.title,
              ItemOutcome.failed,
              '${e.displayMessage}: ${e.message}'
              '${_isRateLimited(e) ? ' (rate-limited; use Retry failed later)' : ''}',
              entry,
            ),
          );
          break;
        }
      }
      _update(
        job.id,
        (j) => j.copyWith(items: [...results], files: [...files]),
      );
      if (stoppedBy.isNotEmpty) break;
      // Optional pause between videos (Settings) to avoid rate limits.
      if (delay > 0 && i < entries.length - 1) {
        _update(job.id, (j) => j.copyWith(stage: () => 'Waiting ${delay}s'));
        if (!await _waitUnlessStopped(job.id, Duration(seconds: delay))) {
          stoppedBy = _pauseRequested.contains(job.id) ? 'pause' : 'cancel';
          break;
        }
      }
    }

    _cancelRequested.remove(job.id);
    final paused = stoppedBy == 'pause' && _pauseRequested.remove(job.id);
    final cancelled =
        stoppedBy == 'cancel' || (stoppedBy == 'pause' && !paused);
    final failed = results.where((r) => r.outcome == ItemOutcome.failed).length;
    _update(
      job.id,
      (j) => j.copyWith(
        status: paused
            ? JobStatus.paused
            : cancelled
            ? JobStatus.cancelled
            : files.isEmpty && failed > 0
            ? JobStatus.failed
            : JobStatus.completed,
        percent: () => (cancelled || paused) ? j.percent : 100,
        stage: () => paused ? 'Paused — resume to continue' : null,
        speed: () => null,
        eta: () => null,
        itemPercent: () => null,
        items: [...results],
        files: [...files],
        error: () => paused
            ? null
            : cancelled
            ? const DownloadException(
                DownloadErrorKind.cancelled,
                'Download cancelled',
              )
            : failed > 0
            ? DownloadException(
                DownloadErrorKind.unknown,
                '$failed of ${entries.length} videos failed',
              )
            : null,
      ),
    );
  }

  static String _folderName(String title) {
    final clean = title
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final short = clean.length > 100 ? clean.substring(0, 100).trim() : clean;
    return short.isEmpty ? 'Playlist' : short;
  }
}
