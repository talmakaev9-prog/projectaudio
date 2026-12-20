import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/downloads/domain/media_downloader.dart';
import 'package:projectaudio/features/downloads/domain/ytdlp_output.dart';

void main() {
  group('progress lines', () {
    test('in-flight line with size, speed and ETA', () {
      final p = YtDlpOutput.parseProgress(
        '[download]  42.3% of ~  3.21MiB at  1.20MiB/s ETA 00:02 (frag 3/10)',
      );
      expect(p, isNotNull);
      expect(p!.percent, closeTo(42.3, 1e-9));
      expect(p.totalSize, '3.21MiB');
      expect(p.speed, '1.20MiB/s');
      expect(p.eta, const Duration(seconds: 2));
    });

    test('finished line', () {
      final p = YtDlpOutput.parseProgress(
        '[download] 100% of    3.21MiB in 00:00:03 at 1.01MiB/s',
      );
      expect(p!.percent, 100);
      expect(p.speed, '1.01MiB/s');
      expect(p.eta, isNull);
    });

    test('unknown speed / ETA', () {
      final p = YtDlpOutput.parseProgress(
        '[download]   0.0% of 5.00MiB at Unknown B/s ETA Unknown',
      );
      expect(p!.percent, 0);
      expect(p.speed, isNull);
      expect(p.eta, isNull);
    });

    test('non-progress lines', () {
      expect(
        YtDlpOutput.parseProgress('[youtube] abc: Downloading webpage'),
        isNull,
      );
      expect(
        YtDlpOutput.parseProgress('[download] Destination: /a/b.webm'),
        isNull,
      );
    });

    test('ETA formats', () {
      expect(YtDlpOutput.parseEta('05'), const Duration(seconds: 5));
      expect(YtDlpOutput.parseEta('01:05'), const Duration(seconds: 65));
      expect(YtDlpOutput.parseEta('1:01:05'), const Duration(seconds: 3665));
      expect(YtDlpOutput.parseEta('Unknown'), isNull);
    });
  });

  group('destinations', () {
    test('download / extract / merge / already downloaded', () {
      expect(
        YtDlpOutput.destination('[download] Destination: /x/a b.webm'),
        '/x/a b.webm',
      );
      expect(
        YtDlpOutput.destination('[ExtractAudio] Destination: /x/a.mp3'),
        '/x/a.mp3',
      );
      expect(
        YtDlpOutput.destination('[Merger] Merging formats into "/x/a.mkv"'),
        '/x/a.mkv',
      );
      expect(
        YtDlpOutput.destination(
          '[download] /x/a.m4a has already been downloaded',
        ),
        '/x/a.m4a',
      );
      expect(YtDlpOutput.destination('[info] Writing JSON'), isNull);
    });

    test('printed path file: blank and NA lines dropped, CRLF tolerated', () {
      expect(YtDlpOutput.parsePrintedPaths('/a/1.m4a\r\n\nNA\n/a/2.m4a\n'), [
        '/a/1.m4a',
        '/a/2.m4a',
      ]);
    });
  });

  group('error classification', () {
    final cases = <String, DownloadErrorKind>{
      'ERROR: [youtube] abc: Private video. Sign in if you have access':
          DownloadErrorKind.private,
      'ERROR: [youtube] abc: Video unavailable': DownloadErrorKind.unavailable,
      'ERROR: [youtube] abc: The uploader has not made this video available in your country':
          DownloadErrorKind.geoBlocked,
      'ERROR: Unsupported URL: https://example.com':
          DownloadErrorKind.unsupportedUrl,
      "ERROR: [youtube] abc: Sign in to confirm you're not a bot":
          DownloadErrorKind.extractorOutdated,
      'ERROR: [youtube] abc: nsig extraction failed: You may experience throttling':
          DownloadErrorKind.extractorOutdated,
      'ERROR: Unable to extract uploader id; please report this issue':
          DownloadErrorKind.extractorOutdated,
      'ERROR: Sign in to confirm your age. This video may be inappropriate':
          DownloadErrorKind.loginRequired,
      'ERROR: [soundcloud] Unable to download JSON metadata: <urlopen error [Errno 101] Network is unreachable>':
          DownloadErrorKind.network,
      'ERROR: Read timed out.': DownloadErrorKind.network,
      'something odd happened': DownloadErrorKind.unknown,
    };
    cases.forEach((text, kind) {
      test(kind.name, () => expect(YtDlpOutput.classifyError(text), kind));
    });

    test('SoundCloud "no allowed format" means a Go+ preview-only track', () {
      const err =
          'ERROR: [soundcloud] 123: Requested format is not available. Use --list-formats for a list of available formats';
      expect(
        YtDlpOutput.classifyError(err, site: MediaSite.soundcloud),
        DownloadErrorKind.subscriptionRequired,
      );
      expect(
        YtDlpOutput.classifyError(err, site: MediaSite.youtube),
        isNot(DownloadErrorKind.subscriptionRequired),
      );
      expect(
        YtDlpOutput.countFormatUnavailable(
          '$err\nWARNING: x\nERROR: [soundcloud] 456: requested format is not available\n',
        ),
        2,
      );
      const e = DownloadException(DownloadErrorKind.subscriptionRequired, 'x');
      expect(e.retryable, isFalse);
      expect(e.displayMessage, contains('30-second preview'));
    });

    test('last ERROR line is surfaced', () {
      expect(
        YtDlpOutput.lastErrorLine(
          'WARNING: x\nERROR: first\nsome trace\nERROR: final one\n',
        ),
        'ERROR: final one',
      );
      expect(YtDlpOutput.lastErrorLine('just text\n'), 'just text');
    });

    test('DownloadException flags', () {
      const outdated = DownloadException(
        DownloadErrorKind.extractorOutdated,
        'x',
      );
      expect(outdated.suggestsUpdate, isTrue);
      expect(outdated.retryable, isTrue);
      const priv = DownloadException(DownloadErrorKind.private, 'x');
      expect(priv.retryable, isFalse);
    });
  });
}
