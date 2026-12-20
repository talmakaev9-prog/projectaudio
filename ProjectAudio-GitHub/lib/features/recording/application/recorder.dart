/// Live radio recorder (no ffmpeg): plain Icecast/Shoutcast streams are
/// written as they arrive; HLS (Radiko via the proxy) is recorded by
/// polling the playlist and appending each new segment. MP3, ADTS-AAC and
/// MPEG-TS can be concatenated, so a recording cut by a network drop or by
/// Android killing the app is still a playable file.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../../core/services/background_work.dart';
import '../../../core/services/storage_service.dart';
import '../../../core/utils/filename.dart';
import '../../../data/audio/playback_source.dart';
import '../../../main.dart'
    show recordingRepositoryProvider, storageServiceProvider;
import '../../music/application/music_providers.dart'
    show scanControllerProvider;

class RecordingSession {
  const RecordingSession({
    required this.stationName,
    required this.startedAt,
    this.show,
    this.path,
    this.bytes = 0,
    this.reconnecting = false,
    this.error,
  });

  final String stationName;
  final String? show;
  final DateTime startedAt;

  /// Known once the first audio arrives (the extension depends on it).
  final String? path;
  final int bytes;
  final bool reconnecting;
  final String? error;

  RecordingSession copyWith({
    String? path,
    int? bytes,
    bool? reconnecting,
    String? Function()? error,
  }) => RecordingSession(
    stationName: stationName,
    show: show,
    startedAt: startedAt,
    path: path ?? this.path,
    bytes: bytes ?? this.bytes,
    reconnecting: reconnecting ?? this.reconnecting,
    error: error != null ? error() : this.error,
  );
}

/// Extension for an audio payload: content type first, then magic bytes.
String audioExtension(List<int> head, {String? contentType}) {
  final ct = (contentType ?? '').toLowerCase();
  if (ct.contains('mpeg') && !ct.contains('mp2t') && !ct.contains('mpegurl')) {
    return 'mp3';
  }
  if (ct.contains('aac')) return 'aac';
  if (ct.contains('ogg') || ct.contains('opus')) return 'ogg';
  if (ct.contains('flac')) return 'flac';
  if (ct.contains('mp2t')) return 'ts';

  var i = 0;
  // Skip an ID3v2 tag (HLS packed audio starts with one).
  if (head.length >= 10 &&
      head[0] == 0x49 &&
      head[1] == 0x44 &&
      head[2] == 0x33) {
    final size =
        (head[6] & 0x7f) << 21 |
        (head[7] & 0x7f) << 14 |
        (head[8] & 0x7f) << 7 |
        (head[9] & 0x7f);
    i = 10 + size;
  }
  if (head.length > i && head[i] == 0x47) return 'ts';
  if (head.length > i + 3 &&
      head[i] == 0x4f &&
      head[i + 1] == 0x67 &&
      head[i + 2] == 0x67 &&
      head[i + 3] == 0x53) {
    return 'ogg';
  }
  if (head.length > i + 1 && head[i] == 0xff) {
    final b = head[i + 1];
    if ((b & 0xf6) == 0xf0) return 'aac'; // ADTS
    if ((b & 0xe0) == 0xe0) return 'mp3'; // MPEG audio frame
  }
  return 'aac';
}

/// Minimal M3U8 reader: variant playlists, segments, target duration.
class HlsPlaylist {
  HlsPlaylist(
    this.variants,
    this.segments,
    this.targetDuration,
    this.ended, {
    this.usesFmp4 = false,
  });
  final List<Uri> variants;
  final List<Uri> segments;
  final int targetDuration;
  final bool ended;
  final bool usesFmp4;

  static HlsPlaylist parse(String text, Uri base) {
    final variants = <Uri>[];
    final segments = <Uri>[];
    var target = 6;
    var ended = false;
    var fmp4 = false;
    var nextIsVariant = false;
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        nextIsVariant = true;
      } else if (line.startsWith('#EXT-X-TARGETDURATION:')) {
        target = int.tryParse(line.split(':').last.split('.').first) ?? 6;
      } else if (line.startsWith('#EXT-X-ENDLIST')) {
        ended = true;
      } else if (line.startsWith('#EXT-X-MAP')) {
        fmp4 = true;
      } else if (!line.startsWith('#')) {
        final uri = keyed(base.resolve(line), base);
        if (nextIsVariant) {
          variants.add(uri);
          nextIsVariant = false;
        } else {
          segments.add(uri);
        }
      }
    }
    return HlsPlaylist(variants, segments, target, ended, usesFmp4: fmp4);
  }

  /// The proxy authenticates every request with `?k=`: copy it to
  /// same-host URLs that lack it.
  static Uri keyed(Uri url, Uri from) {
    final k = from.queryParameters['k'];
    if (k == null ||
        url.host != from.host ||
        url.queryParameters.containsKey('k')) {
      return url;
    }
    return url.replace(queryParameters: {...url.queryParameters, 'k': k});
  }
}

class RadioRecorder extends Notifier<RecordingSession?> {
  http.Client? _client;
  IOSink? _sink;
  bool _stop = false;
  Completer<void>? _done;
  int? _rowId;
  String? _plannedBase;
  DateTime _lastEmit = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  RecordingSession? build() {
    ref.onDispose(() {
      _stop = true;
      _client?.close();
    });
    return null;
  }

  bool get isRecording => state != null;

  /// Starts recording [src] (a live station). [show] goes into the name.
  Future<void> start(PlaybackSource src, {String? show}) async {
    if (state != null || !src.isLive) return;
    final station = '${src.extras['stationName'] ?? src.title}';
    final started = DateTime.now();
    _stop = false;
    _lastPath = null;
    _done = Completer<void>();
    _sink = null;
    _rowId = null;
    final showPart = (show == null || show.trim().isEmpty)
        ? ''
        : ' - ${show.trim()}';
    var base = sanitizeFileName('$station$showPart');
    if (base.length > 90) base = base.substring(0, 90).trim();
    _plannedBase = '${base}_${recordingTimestamp(started)}';
    state = RecordingSession(
      stationName: station,
      show: show,
      startedAt: started,
    );
    // Foreground service: keeps recording when the screen is off / app hidden.
    unawaited(
      ref
          .read(backgroundWorkProvider)
          .set(
            'recording',
            title: 'Recording $station',
            text: show ?? 'Starting…',
          ),
    );

    final url = Uri.parse(src.uri);
    final hls = url.path.toLowerCase().endsWith('.m3u8');
    unawaited(() async {
      try {
        if (hls) {
          await _recordHls(url);
        } else {
          await _recordDirect(url);
        }
      } catch (e) {
        _setError('$e');
      } finally {
        await _finish(src);
      }
    }());
  }

  /// Stops and finalizes; returns the saved file (null if nothing arrived).
  Future<String?> stop() async {
    if (state == null) return null;
    _stop = true;
    _client?.close();
    await _done?.future;
    return _lastPath;
  }

  String? _lastPath;

  // ---------------------------------------------------------------- writing

  Future<void> _write(List<int> bytes, {String? contentType}) async {
    if (bytes.isEmpty) return;
    var sink = _sink;
    if (sink == null) {
      final ext = audioExtension(
        bytes.length > 64 * 1024 ? bytes.sublist(0, 64 * 1024) : bytes,
        contentType: contentType,
      );
      final path = await _openFile(ext);
      sink = _sink!;
      state = state?.copyWith(path: path);
    }
    sink.add(bytes);
    final s = state;
    if (s == null) return;
    final total = s.bytes + bytes.length;
    final now = DateTime.now();
    if (now.difference(_lastEmit).inMilliseconds > 500) {
      _lastEmit = now;
      state = s.copyWith(bytes: total, reconnecting: false, error: () => null);
      final elapsed = now.difference(s.startedAt);
      unawaited(
        ref
            .read(backgroundWorkProvider)
            .set(
              'recording',
              title: 'Recording ${s.stationName}',
              text: [
                if (s.show != null) s.show!,
                '${elapsed.inMinutes}:${(elapsed.inSeconds % 60).toString().padLeft(2, '0')}',
                StorageService.humanBytes(total),
              ].join(' · '),
            ),
      );
    } else {
      // Keep the count exact without rebuilding listeners too often.
      state = s.copyWith(bytes: total);
    }
  }

  /// Opens `<Recordings>/<name>.<ext>`; falls back to private storage when
  /// Android refuses that file type in the chosen shared folder.
  Future<String> _openFile(String ext) async {
    final storage = ref.read(storageServiceProvider);
    final dirs = [
      (await storage.recordingsDir()).path,
      p.join((await storage.root()).path, 'Recordings'),
    ];
    Object? lastError;
    for (final dir in dirs) {
      try {
        await Directory(dir).create(recursive: true);
        final path = collisionFreePath(dir, '$_plannedBase.$ext');
        final file = File(path);
        await file.create(); // surfaces permission errors before writing
        _sink = file.openWrite(mode: FileMode.writeOnly);
        _lastPath = path;
        _rowId = await ref
            .read(recordingRepositoryProvider)
            .startRecording(
              source: 'radio',
              stationName: state?.stationName ?? 'Radio',
              streamUrl: '',
              filePath: path,
            );
        return path;
      } catch (e) {
        lastError = e;
        try {
          await _sink?.close();
        } catch (_) {}
        _sink = null;
      }
    }
    throw FileSystemException('Cannot create the recording file: $lastError');
  }

  void _setError(String message) {
    state = state?.copyWith(error: () => message, reconnecting: false);
  }

  Future<void> _finish(PlaybackSource src) async {
    try {
      await _sink?.flush();
      await _sink?.close();
    } catch (_) {}
    _sink = null;
    _client?.close();
    _client = null;
    final id = _rowId;
    if (id != null) {
      await ref.read(recordingRepositoryProvider).stopRecording(id);
      // Make the new file show up in the library.
      unawaited(ref.read(scanControllerProvider.notifier).scan());
    }
    final error = state?.error;
    state = null;
    unawaited(ref.read(backgroundWorkProvider).clear('recording'));
    _done?.complete();
    if (error != null && id == null) _lastPath = null;
  }

  // ---------------------------------------------------------------- direct

  Future<void> _recordDirect(Uri url) async {
    var failures = 0;
    while (!_stop) {
      _client = http.Client();
      try {
        final req = http.Request('GET', url)
          ..headers['User-Agent'] = 'ProjectAudio/1.0'
          ..headers['Icy-MetaData'] = '0';
        final res = await _client!
            .send(req)
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) {
          throw HttpException('HTTP ${res.statusCode}');
        }
        final type = res.headers['content-type'];
        await for (final chunk in res.stream) {
          if (_stop) break;
          await _write(chunk, contentType: type);
          failures = 0;
        }
      } catch (e) {
        if (_stop) break;
        failures++;
        if (failures > 5) {
          _setError('Stream lost: $e');
          break;
        }
      } finally {
        _client?.close();
      }
      if (_stop) break;
      state = state?.copyWith(reconnecting: true);
      await Future<void>.delayed(Duration(seconds: 2 * (failures + 1)));
    }
  }

  // ---------------------------------------------------------------- HLS

  Future<void> _recordHls(Uri playlistUrl) async {
    _client = http.Client();
    var media = playlistUrl;
    final seen = LinkedHashSet<String>();
    var failures = 0;
    var first = true;
    while (!_stop) {
      try {
        final res = await _client!
            .get(media, headers: const {'User-Agent': 'ProjectAudio/1.0'})
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200)
          throw HttpException('HTTP ${res.statusCode}');
        final pl = HlsPlaylist.parse(res.body, media);
        if (pl.variants.isNotEmpty) {
          media = pl.variants.first;
          continue;
        }
        if (pl.usesFmp4) {
          _setError('This stream uses a format that can\'t be recorded yet');
          break;
        }
        // Start at the live edge, not at the oldest segment in the window.
        final segments = first && pl.segments.length > 3
            ? pl.segments.sublist(pl.segments.length - 3)
            : pl.segments;
        if (first) {
          for (final s in pl.segments) {
            if (!segments.contains(s)) seen.add(s.toString());
          }
          first = false;
        }
        for (final seg in segments) {
          if (_stop) break;
          if (!seen.add(seg.toString())) continue;
          final data = await _client!
              .get(seg, headers: const {'User-Agent': 'ProjectAudio/1.0'})
              .timeout(const Duration(seconds: 20));
          if (data.statusCode != 200) {
            throw HttpException('Segment HTTP ${data.statusCode}');
          }
          await _write(
            Uint8List.fromList(data.bodyBytes),
            contentType: data.headers['content-type'],
          );
        }
        while (seen.length > 500) {
          seen.remove(seen.first);
        }
        failures = 0;
        state = state?.copyWith(reconnecting: false);
        if (pl.ended) break; // timefree / finished programme
        final wait = (pl.targetDuration / 2).clamp(2, 10).toInt();
        await _sleep(Duration(seconds: wait));
      } catch (e) {
        if (_stop) break;
        failures++;
        if (failures > 6) {
          _setError('Stream lost: $e');
          break;
        }
        state = state?.copyWith(reconnecting: true);
        _client?.close();
        _client = http.Client();
        await _sleep(Duration(seconds: 2 * failures));
      }
    }
  }

  Future<void> _sleep(Duration d) async {
    final end = DateTime.now().add(d);
    while (!_stop && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
}

final radioRecorderProvider =
    NotifierProvider<RadioRecorder, RecordingSession?>(RadioRecorder.new);
