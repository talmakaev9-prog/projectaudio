/// Riverpod views of the audio handler for the player UI, plus helpers that
/// turn library rows into [PlaybackSource]s.
library;

import 'package:audio_service/audio_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

import '../../../data/audio/playback_source.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart' show audioHandlerProvider;

final mediaItemProvider = StreamProvider<MediaItem?>(
  (ref) => ref.watch(audioHandlerProvider).mediaItem,
);

final queueItemsProvider = StreamProvider<List<MediaItem>>(
  (ref) => ref.watch(audioHandlerProvider).queue,
);

final playerStateProvider = StreamProvider<PlayerState>(
  (ref) => ref.watch(audioHandlerProvider).playerStateStream,
);

final positionProvider = StreamProvider<Duration>(
  (ref) => ref.watch(audioHandlerProvider).positionStream,
);

final durationProvider = StreamProvider<Duration?>(
  (ref) => ref.watch(audioHandlerProvider).durationStream,
);

/// Live song title from internet-radio ICY metadata.
final icyTitleProvider = StreamProvider<String?>(
  (ref) => ref.watch(audioHandlerProvider).icyTitleStream,
);

/// Latest playback error (null after a successful load).
final playbackErrorProvider = StreamProvider<String?>(
  (ref) => ref.watch(audioHandlerProvider).errorStream,
);

/// One-off playback information (e.g. stations skipped because they were
/// unreachable). Shown as a snackbar by `PlaybackErrorListener`.
final playbackNoticeProvider = StreamProvider<String>(
  (ref) => ref.watch(audioHandlerProvider).noticeStream,
);

/// App volume 0..1.
final volumeProvider = StreamProvider<double>(
  (ref) => ref.watch(audioHandlerProvider).volumeStream,
);

/// Library track → playable source.
PlaybackSource trackSource(Track t) => PlaybackSource(
  kind: PlaybackKind.track,
  key: 'track:${t.path}',
  uri: t.path,
  title: t.title ?? p.basenameWithoutExtension(t.path),
  artist: t.artist,
  album: t.album,
  artworkUri: t.coverPath,
  trackId: t.id,
);

/// Any local audio file (file manager preview of a file not in the library).
PlaybackSource fileSource(String path) => PlaybackSource(
  kind: PlaybackKind.track,
  key: 'track:$path',
  uri: path,
  title: p.basenameWithoutExtension(path),
);

/// Podcast episode → playable source (downloaded file preferred).
PlaybackSource episodeSource(Episode e, {Podcast? show}) {
  final local = e.localPath;
  return PlaybackSource(
    kind: PlaybackKind.episode,
    key: 'episode:${e.id}',
    uri: (local != null && local.isNotEmpty) ? local : e.enclosureUrl,
    title: e.title,
    artist: show?.title ?? show?.author,
    album: show?.title,
    artworkUri: show?.artworkUrl,
    episodeId: e.id,
  );
}

/// True while a dropped live stream is being re-opened.
final reconnectingProvider = StreamProvider<bool>(
  (ref) => ref.watch(audioHandlerProvider).reconnectingStream,
);

extension MediaItemKind on MediaItem {
  bool get isStation => extras?['kind'] == PlaybackKind.station.name;

  /// Live radio (not a timefree replay or a file).
  bool get isLiveRadio => isStation && extras?['live'] == true;

  String? extra(String key) {
    final v = extras?[key];
    return v == null ? null : '$v';
  }
}
