import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/core/services/secure_settings.dart';
import 'package:projectaudio/features/downloads/application/download_queue.dart';
import 'package:projectaudio/features/downloads/domain/media_downloader.dart';
import 'package:projectaudio/main.dart' show secureSettingsProvider;

/// Scriptable engine: each run waits for the test to complete it.
class FakeDownloader implements MediaDownloader {
  final runs = <({String id, String url, List<String> args})>[];
  final _pending = <String, Completer<EngineRunResult>>{};
  final _progress = StreamController<DownloadProgress>.broadcast();
  final cancelled = <String>[];

  @override
  bool get isSupported => true;
  @override
  Future<void> init() async {}
  @override
  Future<String?> engineVersion() async => '2026.12.06';
  @override
  Future<String?> updateEngine() async => 'DONE';
  @override
  Stream<DownloadProgress> get progress => _progress.stream;

  @override
  Future<EngineRunResult> run(String jobId, String url, List<String> args) {
    runs.add((id: jobId, url: url, args: args));
    return (_pending[jobId] = Completer<EngineRunResult>()).future;
  }

  @override
  Future<bool> cancel(String jobId) async {
    cancelled.add(jobId);
    _pending
        .remove(jobId)
        ?.completeError(
          const DownloadException(
            DownloadErrorKind.cancelled,
            'Download cancelled',
          ),
        );
    return true;
  }

  /// Writes [files] to the job's --print-to-file target, then succeeds.
  void finish(String jobId, List<String> files) {
    final args = runs.firstWhere((r) => r.id == jobId).args;
    final i = args.indexOf('--print-to-file');
    File(args[i + 2]).writeAsStringSync(files.join('\n'));
    _pending.remove(jobId)!.complete(const EngineRunResult());
  }

  /// Completes a run with stdout (playlist listings).
  void respond(String jobId, String out) =>
      _pending.remove(jobId)!.complete(EngineRunResult(out: out));

  void fail(
    String jobId,
    String stderr, {
    List<String> partial = const [],
    DownloadErrorKind kind = DownloadErrorKind.unknown,
  }) {
    if (partial.isNotEmpty) {
      final args = runs.firstWhere((r) => r.id == jobId).args;
      final i = args.indexOf('--print-to-file');
      File(args[i + 2]).writeAsStringSync(partial.join('\n'));
    }
    _pending
        .remove(jobId)!
        .completeError(
          DownloadException(
            kind,
            stderr.trim().split('\n').last,
            details: stderr,
          ),
        );
  }

  void emit(DownloadProgress p) => _progress.add(p);
}

/// Long enough for the queue's file work on a slow disk (30 ms was flaky
/// on Windows).
Future<void> settle() =>
    Future<void>.delayed(const Duration(milliseconds: 150));

void main() {
  late Directory tmp;
  late FakeDownloader engine;
  late ProviderContainer container;
  late List<List<String>> indexed;

  setUp(() {
    // Publish progress on the next tick instead of every 250 ms.
    DownloadQueueNotifier.progressInterval = Duration.zero;
    tmp = Directory.systemTemp.createTempSync('pa_dl');
    engine = FakeDownloader();
    indexed = [];
    container = ProviderContainer(
      overrides: [
        mediaDownloaderProvider.overrideWithValue(engine),
        downloadDirsProvider.overrideWith(
          (ref) async => DownloadDirs(
            youtube: '${tmp.path}/YouTube',
            soundcloud: '${tmp.path}/SoundCloud',
            temp: tmp.path,
          ),
        ),
        libraryIndexerProvider.overrideWithValue((files) async {
          indexed.add(files);
        }),
        secureSettingsProvider.overrideWithValue(
          SecureSettings.inMemory({SecureSettings.kSoundcloudAuthToken: 'TOK'}),
        ),
      ],
    );
  });

  tearDown(() {
    container.dispose();
    tmp.deleteSync(recursive: true);
  });

  List<DownloadJob> jobs() => container.read(downloadQueueProvider);
  DownloadQueueNotifier queue() =>
      container.read(downloadQueueProvider.notifier);

  test(
    'runs jobs one at a time, indexes files, cleans the print file',
    () async {
      final a = queue().enqueue(
        url: 'https://youtu.be/a',
        title: 'A',
        format: AudioFormatChoice.mp3,
      );
      final b = queue().enqueue(url: 'https://youtu.be/b', title: 'B');
      await settle();

      expect(engine.runs.map((r) => r.id), [a]);
      expect(jobs().firstWhere((j) => j.id == a).status, JobStatus.running);
      expect(jobs().firstWhere((j) => j.id == b).status, JobStatus.queued);

      engine.emit(
        DownloadProgress(jobId: a, percent: 50, line: '[download] 50%'),
      );
      await settle();
      expect(jobs().firstWhere((j) => j.id == a).percent, 50);

      engine.finish(a, ['${tmp.path}/YouTube/A [a].mp3']);
      await settle();

      final done = jobs().firstWhere((j) => j.id == a);
      expect(done.status, JobStatus.completed);
      expect(done.files, ['${tmp.path}/YouTube/A [a].mp3']);
      expect(indexed, [
        ['${tmp.path}/YouTube/A [a].mp3'],
      ]);
      expect(File('${tmp.path}/ytdlp_$a.txt').existsSync(), isFalse);
      expect(engine.runs.map((r) => r.id), [a, b]);
    },
  );

  test(
    'SoundCloud jobs use the scdl preset, scoped URL and stored token',
    () async {
      final id = queue().enqueue(
        url: 'https://soundcloud.com/someone',
        title: 'someone',
        scOptions: const SoundCloudOptions(scope: SoundCloudScope.likes),
      );
      await settle();
      final run = engine.runs.single;
      expect(run.id, id);
      expect(run.url, 'https://soundcloud.com/someone/likes');
      expect(run.args, containsAll(['--use-extractors', 'soundcloud.*']));
      expect(run.args[run.args.indexOf('--password') + 1], 'TOK');
      expect(
        run.args[run.args.indexOf('--download-archive') + 1],
        '${tmp.path}/soundcloud-archive.txt',
      );
    },
  );

  test('cancel running and queued jobs; retry re-queues', () async {
    final a = queue().enqueue(url: 'https://youtu.be/a', title: 'A');
    final b = queue().enqueue(url: 'https://youtu.be/b', title: 'B');
    await settle();

    await queue().cancel(b); // queued
    expect(jobs().firstWhere((j) => j.id == b).status, JobStatus.cancelled);

    await queue().cancel(a); // running
    await settle();
    expect(engine.cancelled, [a]);
    expect(jobs().firstWhere((j) => j.id == a).status, JobStatus.cancelled);
    expect(engine.runs.map((r) => r.id), [a], reason: 'b must not start');

    queue().retry(b);
    await settle();
    expect(engine.runs.map((r) => r.id), [a, b]);
    expect(jobs().firstWhere((j) => j.id == b).status, JobStatus.running);
  });

  test(
    'failure without output → failed; saving nothing is never "done"',
    () async {
      final a = queue().enqueue(url: 'https://youtu.be/a', title: 'A');
      await settle();
      engine.fail(a, 'ERROR: Video unavailable');
      await settle();
      expect(jobs().single.status, JobStatus.failed);
      expect(indexed, isEmpty);

      final b = queue().enqueue(url: 'https://youtu.be/b', title: 'B');
      await settle();
      engine.finish(b, const []); // exit 0, no file written
      await settle();
      final job = jobs().firstWhere((j) => j.id == b);
      expect(job.status, JobStatus.failed);
      expect(job.percent, isNot(100));
      expect(job.error!.message, contains('without saving'));
    },
  );

  test('YouTube playlist: listed first, then one run per video with '
      'item telemetry and per-item results', () async {
    final id = queue().enqueue(
      url: 'https://www.youtube.com/playlist?list=PL',
      title: 'PL',
      wholePlaylist: true,
    );
    await settle();
    expect(engine.runs.single.id, '$id-list');
    expect(engine.runs.single.args, contains('--flat-playlist'));
    expect(jobs().single.stage, 'Reading playlist…');

    engine.respond(
      '$id-list',
      jsonEncode({
        'title': 'My List',
        'entries': [
          {'id': 'v1', 'title': 'One'},
          {'id': 'v2', 'title': '[Private video]'},
          {'id': 'v3', 'title': 'Three'},
        ],
      }),
    );
    await settle();
    final first = engine.runs.last;
    expect(first.id, '$id-1');
    expect(first.url, 'https://www.youtube.com/watch?v=v1');
    expect(first.args, contains('--no-playlist'));
    var job = jobs().single;
    expect((job.itemIndex, job.itemCount, job.itemTitle), (1, 3, 'One'));

    engine.emit(
      DownloadProgress(
        jobId: '$id-1',
        line: '[download]  50.0% of    3.00MiB at  1.00MiB/s ETA 00:03',
      ),
    );
    await settle();
    job = jobs().single;
    expect(job.itemPercent, 50);
    expect(job.percent!.round(), 17); // (0 + 0.5) / 3
    expect(job.speed, '1.00MiB/s');
    expect(job.eta, const Duration(seconds: 3));

    engine.finish('$id-1', ['${tmp.path}/out/1 - One [v1].m4a']);
    await settle();
    // v2 is private: skipped without a run.
    expect(engine.runs.last.id, '$id-3');
    engine.fail(
      '$id-3',
      'ERROR: [youtube] v3: Video unavailable',
      kind: DownloadErrorKind.unavailable,
    );
    await settle();

    job = jobs().single;
    expect(job.status, JobStatus.completed);
    expect(job.files, ['${tmp.path}/out/1 - One [v1].m4a']);
    expect(job.items.map((i) => i.outcome), [
      ItemOutcome.saved,
      ItemOutcome.skipped,
      ItemOutcome.failed,
    ]);
    expect(job.items.last.message, contains('Video unavailable'));
    expect(job.error!.message, '1 of 3 videos failed');
    expect(indexed.single, hasLength(1));
  });

  test('empty playlist listing fails with a clear reason', () async {
    final id = queue().enqueue(
      url: 'https://www.youtube.com/playlist?list=PL',
      title: 'PL',
      wholePlaylist: true,
    );
    await settle();
    engine.respond('$id-list', jsonEncode({'title': 'x', 'entries': []}));
    await settle();
    expect(jobs().single.status, JobStatus.failed);
    expect(jobs().single.error!.message, contains('empty'));
  });

  test('cancelling a playlist stops after the current video', () async {
    final id = queue().enqueue(
      url: 'https://www.youtube.com/playlist?list=PL',
      title: 'PL',
      wholePlaylist: true,
    );
    await settle();
    engine.respond(
      '$id-list',
      jsonEncode({
        'entries': [
          {'id': 'a', 'title': 'A'},
          {'id': 'b', 'title': 'B'},
        ],
      }),
    );
    await settle();
    await queue().cancel(id);
    await settle();
    expect(engine.cancelled, ['$id-1']);
    expect(jobs().single.status, JobStatus.cancelled);
    expect(engine.runs.map((r) => r.id), ['$id-list', '$id-1']);
  });

  test(
    'SoundCloud Go+ preview-only track fails instead of saving 30 s',
    () async {
      final id = queue().enqueue(
        url: 'https://soundcloud.com/artist/go-plus-song',
        title: 'Go+',
      );
      await settle();
      // What the channel produces: generic "unavailable" from the text.
      engine.fail(
        id,
        'ERROR: [soundcloud] 99: Requested format is not available. '
        'Use --list-formats for a list of available formats',
        kind: DownloadErrorKind.unavailable,
      );
      await settle();
      final job = jobs().single;
      expect(job.status, JobStatus.failed);
      expect(job.error!.kind, DownloadErrorKind.subscriptionRequired);
      expect(job.error!.retryable, isFalse);
      expect(job.skippedPreviewOnly, 1);
      expect(indexed, isEmpty);
    },
  );

  test(
    'SoundCloud playlist keeps full tracks and counts skipped Go+ ones',
    () async {
      final id = queue().enqueue(
        url: 'https://soundcloud.com/artist/sets/mix',
        title: 'Mix',
      );
      await settle();
      engine.fail(
        id,
        'ERROR: [soundcloud] 1: Requested format is not available.\n'
        'ERROR: [soundcloud] 2: Requested format is not available.\n',
        partial: ['${tmp.path}/SoundCloud/Mix/3. a - b.m4a'],
      );
      await settle();
      final job = jobs().single;
      expect(job.status, JobStatus.completed);
      expect(job.skippedPreviewOnly, 2);
      expect(job.files, hasLength(1));
      expect(indexed.single, hasLength(1));
    },
  );

  test('outdated yt-dlp: update once, retry once, then no more', () async {
    final a = queue().enqueue(url: 'https://youtu.be/a', title: 'A');
    await settle();
    engine.fail(
      a,
      'ERROR: unable to extract',
      kind: DownloadErrorKind.extractorOutdated,
    );
    await settle();
    expect(engine.runs.map((r) => r.id), [a, a]); // retried after update
    engine.finish(a, ['${tmp.path}/a.m4a']);
    await settle();
    expect(jobs().single.status, JobStatus.completed);

    final b = queue().enqueue(url: 'https://youtu.be/b', title: 'B');
    await settle();
    engine.fail(
      b,
      'ERROR: unable to extract',
      kind: DownloadErrorKind.extractorOutdated,
    );
    await settle();
    expect(engine.runs.where((r) => r.id == b), hasLength(1));
    expect(jobs().firstWhere((j) => j.id == b).status, JobStatus.failed);
  });

  test('YouTube format errors are not mistaken for Go+', () async {
    queue().enqueue(url: 'https://youtu.be/a', title: 'A');
    await settle();
    engine.fail(
      engine.runs.single.id,
      'ERROR: [youtube] a: Requested format is not available.',
      kind: DownloadErrorKind.unavailable,
    );
    await settle();
    expect(jobs().single.skippedPreviewOnly, 0);
    expect(jobs().single.error!.kind, DownloadErrorKind.unavailable);
  });

  test('remove and clearFinished never drop a running job', () async {
    final a = queue().enqueue(url: 'https://youtu.be/a', title: 'A');
    await settle();
    queue().remove(a);
    queue().clearFinished();
    expect(jobs().single.id, a);
    engine.finish(a, const []);
    await settle();
    queue().clearFinished();
    expect(jobs(), isEmpty);
  });

  test(
    'pause a playlist, resume skips nothing already saved; Retry failed',
    () async {
      final id = queue().enqueue(
        url: 'https://www.youtube.com/playlist?list=PL',
        title: 'PL',
        wholePlaylist: true,
      );
      await settle();
      engine.respond(
        '$id-list',
        jsonEncode({
          'title': 'PL',
          'entries': [
            {'id': 'a1', 'title': 'A'},
            {'id': 'b2', 'title': 'B'},
          ],
        }),
      );
      await settle();
      await queue().pause(id);
      await settle();
      expect(engine.cancelled, ['$id-1']);
      expect(jobs().single.status, JobStatus.paused);

      queue().resume(id);
      await settle();
      expect(jobs().single.status, JobStatus.running);
      expect(engine.runs.last.id, '$id-list'); // listed again, then continues
      engine.respond(
        '$id-list',
        jsonEncode({
          'entries': [
            {'id': 'a1', 'title': 'A'},
            {'id': 'b2', 'title': 'B'},
          ],
        }),
      );
      await settle();
      engine.fail(
        '$id-1',
        'ERROR: [youtube] a1: Video unavailable',
        kind: DownloadErrorKind.unavailable,
      );
      await settle();
      engine.finish('$id-2', ['${tmp.path}/x [b2].m4a']);
      await settle();
      final job = jobs().single;
      expect(job.status, JobStatus.completed);
      expect(job.retryableCount, 1);

      final retryId = queue().retryFailed(id)!;
      await settle();
      // Retry jobs use the stored entries: no listing run.
      expect(engine.runs.last.id, '$retryId-1');
      expect(engine.runs.last.url, 'https://www.youtube.com/watch?v=a1');
    },
  );
}
