/// Dart side of CarPlay. The native scene delegate
/// (`ios/Runner/CarPlaySceneDelegate.swift`) draws the templates; it asks
/// here for list contents and sends taps back. Playback, the Now Playing
/// screen and the steering-wheel buttons need nothing from this file:
/// audio_service already feeds `MPNowPlayingInfoCenter` and
/// `MPRemoteCommandCenter`, which CarPlay reads.
///
/// Channel `projectaudio/carplay`
///   native → Dart  getChildren({parentId}) → [{id, title, subtitle,
///                    artUri, playable, isLive, playing}]
///                  play({mediaId})
///   Dart → native  invalidate({parentId})   a list changed; reload it
///                  nowPlayingChanged()       refresh "playing" markers
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../data/audio/audio_playback_handler.dart';
import '../data/audio/media_library.dart';

class CarPlayBridge {
  CarPlayBridge(this._handler, {MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('projectaudio/carplay');

  final AudioPlaybackHandler _handler;
  final MethodChannel _channel;
  final List<StreamSubscription<Object?>> _subs = [];

  /// Folders whose changes are pushed to the car while it is connected.
  static const _watched = [
    MediaLibrary.favorites,
    MediaLibrary.recentStations,
    MediaLibrary.playlistsId,
    MediaLibrary.podcastsId,
  ];

  void start() {
    _channel.setMethodCallHandler(_onCall);
    final library = _handler.library;
    if (library != null) {
      for (final id in _watched) {
        // skip(1): a BehaviorSubject replays its last value on listen.
        _subs.add(
          library.changes(id).skip(1).listen((_) => _invalidate(id)),
        );
      }
    }
    _subs.add(
      _handler.mediaItem.distinct((a, b) => a?.id == b?.id).listen((_) {
        unawaited(_send('nowPlayingChanged'));
      }),
    );
  }

  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _channel.setMethodCallHandler(null);
  }

  Future<Object?> _onCall(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'getChildren':
        final parent = '${args['parentId'] ?? MediaLibrary.root}';
        final playingKey = _handler.mediaItem.valueOrNull?.id;
        final items = await _handler.getChildren(parent);
        return [
          for (final it in items)
            {
              'id': it.id,
              'title': it.title,
              'subtitle': it.artist ?? it.album,
              'artUri': it.artUri?.toString(),
              'playable': it.playable ?? false,
              'isLive': it.isLive ?? false,
              'playing':
                  playingKey != null && it.id.endsWith('|$playingKey'),
            },
        ];
      case 'play':
        final id = args['mediaId'];
        if (id is String) await _handler.playFromMediaId(id);
        return null;
      default:
        throw MissingPluginException('carplay: ${call.method}');
    }
  }

  void _invalidate(String parentId) =>
      unawaited(_send('invalidate', {'parentId': parentId}));

  Future<void> _send(String method, [Object? args]) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } on MissingPluginException {
      // No car connected (the native side only listens while one is).
    } on PlatformException {
      // Same: ignore, the next connect reloads everything.
    }
  }
}
