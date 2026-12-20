/// Android engine: talks to `YtDlpPlugin.kt` (youtubedl-android).
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../domain/media_downloader.dart';
import '../domain/ytdlp_output.dart';

class YtDlpChannelDownloader implements MediaDownloader {
  YtDlpChannelDownloader({MethodChannel? method, EventChannel? events})
    : _method = method ?? const MethodChannel('projectaudio/ytdlp'),
      _events = events ?? const EventChannel('projectaudio/ytdlp/progress');

  final MethodChannel _method;
  final EventChannel _events;
  Stream<DownloadProgress>? _progress;

  @override
  bool get isSupported => true;

  @override
  Future<void> init() async {
    await _call<Object?>('init');
  }

  @override
  Future<String?> engineVersion() => _call<String>('version');

  @override
  Future<String?> updateEngine() => _call<String>('update');

  @override
  Future<EngineRunResult> run(
    String jobId,
    String url,
    List<String> args,
  ) async {
    final res = await _call<Map<Object?, Object?>>('run', {
      'id': jobId,
      'url': url,
      'args': args,
    });
    return EngineRunResult(
      exitCode: (res?['exitCode'] as num?)?.toInt() ?? 0,
      out: '${res?['out'] ?? ''}',
      err: '${res?['err'] ?? ''}',
    );
  }

  @override
  Future<bool> cancel(String jobId) async =>
      await _method.invokeMethod<bool>('cancel', {'id': jobId}) ?? false;

  @override
  Stream<DownloadProgress> get progress =>
      _progress ??= _events.receiveBroadcastStream().map((e) {
        final m = (e as Map).cast<Object?, Object?>();
        final raw = (m['progress'] as num?)?.toDouble();
        final eta = (m['eta'] as num?)?.toInt();
        final line = '${m['line'] ?? ''}';
        // youtubedl-android reports -1 / 0 between items; fall back to
        // parsing the line itself.
        final parsed = YtDlpOutput.parseProgress(line);
        return DownloadProgress(
          jobId: '${m['id']}',
          percent: (raw != null && raw > 0) ? raw : parsed?.percent,
          eta: (eta != null && eta > 0) ? Duration(seconds: eta) : parsed?.eta,
          line: line,
        );
      }).asBroadcastStream();

  Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _method.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw _map(e);
    } on MissingPluginException {
      throw const DownloadException(
        DownloadErrorKind.notSupportedOnPlatform,
        'yt-dlp channel not registered',
      );
    }
  }

  static DownloadException _map(PlatformException e) {
    final message = e.message ?? e.code;
    if (e.code == 'CANCELLED') {
      return DownloadException(DownloadErrorKind.cancelled, message);
    }
    return DownloadException(
      YtDlpOutput.classifyError(message),
      YtDlpOutput.lastErrorLine(message),
      details: message,
    );
  }
}

/// iOS (and desktop test hosts): no bundled engine yet.
class UnsupportedDownloader implements MediaDownloader {
  const UnsupportedDownloader();

  static const _error = DownloadException(
    DownloadErrorKind.notSupportedOnPlatform,
    'No yt-dlp engine on this platform',
  );

  @override
  bool get isSupported => false;

  @override
  Future<void> init() async {}

  @override
  Future<String?> engineVersion() async => null;

  @override
  Future<String?> updateEngine() async => throw _error;

  @override
  Future<EngineRunResult> run(String jobId, String url, List<String> args) =>
      Future.error(_error);

  @override
  Future<bool> cancel(String jobId) async => false;

  @override
  Stream<DownloadProgress> get progress => const Stream.empty();
}
