/// Restores the persisted play queue on app start.
///
/// The handler persists only source *keys*; this controller resolves them
/// back to [PlaybackSource]s via [PlaybackSourceResolver] and hands the
/// rebuilt queue to the handler (without auto-playing, so a cold start does
/// not blast audio).
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../main.dart'
    show
        audioHandlerProvider,
        prefsProvider,
        databaseProvider,
        radikoApiProvider;
import 'playback_source.dart';
import 'playback_source_resolver.dart';

class AudioSessionController {
  AudioSessionController({
    required this._resolver,
    required this._restoreQueue,
  });

  final PlaybackSourceResolver _resolver;
  final Future<void> Function(List<PlaybackSource>, int) _restoreQueue;

  bool _restored = false;
  bool get restored => _restored;

  /// Resolves the persisted queue and loads it into the handler. Safe to
  /// call more than once (no-op after the first successful restore).
  Future<void> restore() async {
    if (_restored) return;
    final keys = _resolver.readPersistedKeys();
    if (keys.keys.isEmpty) {
      _restored = true;
      return;
    }
    final desired = keys.index >= 0 && keys.index < keys.keys.length
        ? keys.keys[keys.index]
        : null;
    final resolved = await _resolver.resolveQueue(
      keys.keys,
      desiredKey: desired,
    );
    if (resolved.sources.isEmpty) {
      _restored = true;
      return;
    }
    final index = resolved.index >= 0 ? resolved.index : 0;
    await _restoreQueue(resolved.sources, index);
    _restored = true;
  }
}

final playbackSourceResolverProvider = Provider<PlaybackSourceResolver>(
  (ref) => PlaybackSourceResolver(
    ref.watch(databaseProvider),
    ref.watch(prefsProvider),
    radikoLiveUrl: ref.watch(radikoApiProvider).livePlaylistUrl,
    radikoArtworkUrl: ref.watch(radikoApiProvider).artworkUrl,
  ),
);

final audioSessionControllerProvider = Provider<AudioSessionController>(
  (ref) => AudioSessionController(
    resolver: ref.watch(playbackSourceResolverProvider),
    restoreQueue: (sources, index) async {
      final handler = ref.read(audioHandlerProvider);
      await handler.loadQueue(sources, index: index);
    },
  ),
);
