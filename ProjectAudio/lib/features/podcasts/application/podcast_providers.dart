/// Podcast providers and the episode download manager (progress, pause /
/// resume with HTTP Range, cancel, retry, delete).
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../../core/net/discovery_http.dart';
import '../../../core/utils/filename.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart'
    show podcastRepositoryProvider, storageServiceProvider;
import '../data/podcast_service.dart';

final podcastServiceProvider = Provider<PodcastService>((ref) {
  final s = PodcastService(
    ref.watch(podcastRepositoryProvider),
    priority: ref.watch(networkPriorityProvider),
  );
  ref.onDispose(s.close);
  return s;
});

final subscriptionsProvider = StreamProvider<List<Podcast>>(
  (ref) => ref.watch(podcastRepositoryProvider).watchSubscriptions(),
);

final podcastProvider = StreamProvider.family<Podcast?, int>(
  (ref, id) => ref.watch(podcastRepositoryProvider).watchPodcast(id),
);

final episodesProvider = StreamProvider.family<List<Episode>, int>(
  (ref, id) => ref.watch(podcastRepositoryProvider).watchEpisodes(id),
);

/// "Following 12 new shows · 1 couldn't be loaded" after an OPML import.
String opmlImportSummary(({int added, int failed}) result) {
  final added = switch (result.added) {
    0 => 'No new shows to follow',
    1 => 'Following 1 new show',
    final n => 'Following $n new shows',
  };
  return result.failed == 0
      ? added
      : "$added · ${result.failed} couldn't be loaded";
}

final newEpisodesProvider = StreamProvider<List<Episode>>(
  (ref) => ref.watch(podcastRepositoryProvider).watchNewEpisodes(),
);

final downloadedEpisodesProvider = StreamProvider<List<Episode>>(
  (ref) => ref.watch(podcastRepositoryProvider).watchDownloaded(),
);

/// Opening a show from search or a pasted URL: fetch + cache, returns id.
final openShowProvider = FutureProvider.family<int, String>(
  (ref, feedUrl) => ref.read(podcastServiceProvider).openShow(feedUrl),
);

final podcastSearchProvider =
    FutureProvider.family<List<PodcastSearchResult>, String>(
      (ref, term) => ref.read(podcastServiceProvider).search(term),
    );

// ---------------------------------------------------------------- downloads

/// Live progress of an episode download (bytes so far / total).
class EpisodeProgress {
  const EpisodeProgress(this.received, this.total);
  final int received;
  final int? total;
  double? get fraction =>
      (total == null || total == 0) ? null : (received / total!).clamp(0, 1);
}

class _Task {
  _Task(this.client);
  final http.Client client;
  bool paused = false;
}

class EpisodeDownloads extends Notifier<Map<int, EpisodeProgress>> {
  final _tasks = <int, _Task>{};

  @override
  Map<int, EpisodeProgress> build() {
    ref.onDispose(() {
      for (final t in _tasks.values) {
        t.client.close();
      }
    });
    return const {};
  }

  bool isActive(int episodeId) => _tasks.containsKey(episodeId);

  Future<String> _targetPath(Episode e, Podcast? show) async {
    final dir = Directory(
      p.join(
        (await ref.read(storageServiceProvider).podcastsDir()).path,
        sanitizeFileName(show?.title ?? 'Podcast'),
      ),
    );
    if (!dir.existsSync()) dir.createSync(recursive: true);
    var ext = p
        .extension(Uri.tryParse(e.enclosureUrl)?.path ?? '')
        .toLowerCase();
    if (ext.isEmpty || ext.length > 5) ext = '.mp3';
    final base = sanitizeFileName(e.title);
    final short = base.length > 120 ? base.substring(0, 120) : base;
    return p.join(dir.path, '$short$ext');
  }

  /// Unfinished data lives in private storage: Android refuses `.part`
  /// files in shared music folders.
  Future<File> _partFile(Episode e) async {
    final dir = Directory(
      p.join(
        (await ref.read(storageServiceProvider).cacheDir()).path,
        'podcast-partials',
      ),
    );
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File(p.join(dir.path, 'episode-${e.id}.part'));
  }

  /// Starts or resumes a download. A partial file is continued with
  /// an HTTP Range request when the server supports it.
  Future<void> start(Episode e, {Podcast? show}) async {
    if (_tasks.containsKey(e.id)) return;
    final repo = ref.read(podcastRepositoryProvider);
    final target = await _targetPath(e, show);
    final part = await _partFile(e);
    final task = _Task(http.Client());
    _tasks[e.id] = task;

    var received = part.existsSync() ? part.lengthSync() : 0;
    int? total = e.totalBytes;
    _setProgress(e.id, received, total);
    await repo.setDownloadStatus(
      e.id,
      DownloadStatus.downloading,
      downloadedBytes: received,
      totalBytes: total,
    );

    IOSink? sink;
    try {
      var url = Uri.parse(e.enclosureUrl);
      if (url.isScheme('http')) url = url.replace(scheme: 'https');
      final req = http.Request('GET', url)
        ..headers['User-Agent'] = 'ProjectAudio/1.0 (podcast app)';
      if (received > 0) req.headers['Range'] = 'bytes=$received-';
      final res = await task.client
          .send(req)
          .timeout(const Duration(seconds: 30));

      if (res.statusCode == 200 && received > 0) {
        received = 0; // server ignored Range: start over
      } else if (res.statusCode != 200 && res.statusCode != 206) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      final len = res.contentLength;
      if (len != null && len > 0) total = received + len;

      sink = part.openWrite(
        mode: received > 0 ? FileMode.append : FileMode.write,
      );
      var lastWrite = DateTime.now();
      await for (final chunk in res.stream) {
        sink.add(chunk);
        received += chunk.length;
        _setProgress(e.id, received, total);
        if (DateTime.now().difference(lastWrite).inMilliseconds > 1000) {
          lastWrite = DateTime.now();
          unawaited(repo.updateDownloadProgress(e.id, received, total));
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      final file = File(target);
      if (file.existsSync()) file.deleteSync();
      try {
        await part.rename(target);
      } on FileSystemException {
        // Private storage → shared folder / SD card: different volume.
        await part.copy(target);
        await part.delete();
      }
      await repo.setDownloadStatus(
        e.id,
        DownloadStatus.completed,
        localPath: target,
        downloadedBytes: received,
        totalBytes: received,
      );
    } catch (err) {
      await sink?.close();
      if (task.paused) {
        await repo.setDownloadStatus(
          e.id,
          DownloadStatus.paused,
          downloadedBytes: received,
          totalBytes: total,
        );
      } else if (_tasks[e.id] == task) {
        await repo.setDownloadStatus(
          e.id,
          DownloadStatus.failed,
          downloadedBytes: received,
          totalBytes: total,
          errorText: _friendly(err),
        );
      }
    } finally {
      if (_tasks[e.id] == task) _tasks.remove(e.id);
      task.client.close();
      state = {...state}..remove(e.id);
    }
  }

  /// Stops the transfer but keeps the partial file for resume.
  void pause(int episodeId) {
    final t = _tasks[episodeId];
    if (t == null) return;
    t.paused = true;
    t.client.close(); // aborts the stream → caught in start()
  }

  /// Stops and deletes the partial file.
  Future<void> cancel(Episode e, {Podcast? show}) async {
    final t = _tasks.remove(e.id);
    t?.client.close();
    final part = await _partFile(e);
    if (part.existsSync()) await part.delete();
    await ref
        .read(podcastRepositoryProvider)
        .setDownloadStatus(e.id, DownloadStatus.queued);
    state = {...state}..remove(e.id);
  }

  /// Deletes a finished download's file (episode stays in the list).
  Future<void> deleteFile(Episode e) async {
    final path = e.localPath;
    if (path != null) {
      final f = File(path);
      if (f.existsSync()) await f.delete();
    }
    await ref
        .read(podcastRepositoryProvider)
        .setDownloadStatus(e.id, DownloadStatus.queued);
  }

  void _setProgress(int id, int received, int? total) {
    state = {...state, id: EpisodeProgress(received, total)};
  }

  static String _friendly(Object e) {
    if (e is SocketException || e is http.ClientException) {
      return 'Network error';
    }
    if (e is TimeoutException) return 'Timed out';
    if (e is FileSystemException) return 'Storage error: ${e.message}';
    return '$e';
  }
}

final episodeDownloadsProvider =
    NotifierProvider<EpisodeDownloads, Map<int, EpisodeProgress>>(
      EpisodeDownloads.new,
    );

/// Episode status as stored (download state lives in a text column).
DownloadStatus statusOf(Episode e) =>
    downloadStatusFromString(e.downloadStatus);
