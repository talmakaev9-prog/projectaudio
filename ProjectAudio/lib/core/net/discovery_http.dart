/// HTTP plumbing for discovery: Radio Browser, the podcast directory, podcast
/// search and feeds.
///
/// Discovery used to share the default `http.Client()` settings (no connect
/// timeout, unlimited sockets) and ran on the same busy event loop as the
/// download queue. Three things keep it responsive while yt-dlp is
/// downloading:
///
/// * [createDiscoveryClient]: its own connection pool with a short connect
///   timeout, so a dead mirror fails in seconds instead of hanging.
/// * [NetworkPriority]: discovery marks itself busy; the download queue waits
///   for a quiet moment (bounded) before starting the next video, so browsing
///   gets the bandwidth when the user is actually looking at results.
/// * [decodeJsonOffThread] / feed parsing in an isolate: large JSON and RSS
///   bodies are decoded away from the UI isolate.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// A client for one discovery service. Each service owns (and closes) its
/// own client; none of them share a pool with downloads.
http.Client createDiscoveryClient() {
  final io = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 6
    ..userAgent = 'ProjectAudio/1.0';
  return IOClient(io);
}

/// Bodies above this size are decoded on a background isolate.
const _offThreadBytes = 64 * 1024;

/// UTF-8 + JSON decode; big bodies go to a background isolate.
Future<Object?> decodeJsonOffThread(Uint8List bytes) {
  Object? decode() => jsonDecode(utf8.decode(bytes, allowMalformed: true));
  return bytes.length < _offThreadBytes
      ? Future.sync(decode)
      : Isolate.run(decode);
}

/// Lets user-facing discovery requests go first.
///
/// Discovery wraps each request in [run]. The download queue calls
/// [waitForQuiet] before it starts the next engine run (one per playlist
/// video), so while someone is browsing radio or podcasts the next
/// download waits a few seconds instead of competing for the connection.
/// The wait is bounded, so downloads never starve.
class NetworkPriority {
  NetworkPriority({this.grace = graceAfterLastRequest});

  /// How long after the last request discovery still counts as busy.
  final Duration grace;

  int _active = 0;
  DateTime _lastActivity = DateTime.fromMillisecondsSinceEpoch(0);
  Completer<void>? _quiet;

  /// Time after the last discovery request that still counts as "browsing".
  static const graceAfterLastRequest = Duration(seconds: 2);

  bool get busy =>
      _active > 0 ||
      DateTime.now().difference(_lastActivity) < grace;

  Future<T> run<T>(Future<T> Function() request) async {
    _active++;
    _lastActivity = DateTime.now();
    try {
      return await request();
    } finally {
      _active--;
      _lastActivity = DateTime.now();
      if (_active == 0) {
        final waiting = _quiet;
        _quiet = null;
        // Let the grace period pass before waking the download queue.
        if (waiting != null) {
          Timer(grace, () {
            if (!waiting.isCompleted) waiting.complete();
          });
        }
      }
    }
  }

  /// Completes when no discovery request has run for
  /// [graceAfterLastRequest], or after [maxWait], whichever comes first.
  Future<void> waitForQuiet({
    Duration maxWait = const Duration(seconds: 8),
  }) async {
    final deadline = DateTime.now().add(maxWait);
    while (busy) {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) return;
      final quiet = _quiet ??= Completer<void>();
      // Re-check at least every second (the grace period may have run out
      // without a request finishing).
      await Future.any([
        quiet.future,
        Future<void>.delayed(
          left < const Duration(seconds: 1) ? left : const Duration(seconds: 1),
        ),
      ]);
    }
  }
}

final networkPriorityProvider = Provider<NetworkPriority>(
  (ref) => NetworkPriority(),
);
