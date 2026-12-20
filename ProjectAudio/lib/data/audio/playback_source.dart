/// Describes what is currently loaded into the audio player.
library;

/// Kinds of playable content. The [key] doubles as the playback-position
/// storage key (`track:/path`, `station:12`, `episode:34`).
enum PlaybackKind { track, station, episode }

class PlaybackSource {
  const PlaybackSource({
    required this.kind,
    required this.key,
    required this.uri,
    this.title = '',
    this.artist,
    this.album,
    this.artworkUri,
    this.trackId,
    this.stationId,
    this.episodeId,
    this.isLive = false,
    this.extras = const {},
  });

  final PlaybackKind kind;

  /// Stable identity used for position persistence and queue matching.
  final String key;

  /// File path or stream URL to play.
  final String uri;
  final String title;
  final String? artist;
  final String? album;
  final String? artworkUri;

  /// DB row ids (null for ad-hoc sources).
  final int? trackId;
  final int? stationId;
  final int? episodeId;

  /// Live streams have no duration and should not seek.
  final bool isLive;

  /// Extra display data passed to the player UI / media session (simple
  /// values only: String, int, double, bool). E.g. `stationName`,
  /// `radikoStationId`, `codec`, `bitrate`, `timefree`.
  final Map<String, Object?> extras;

  PlaybackSource copyWith({
    String? key,
    String? uri,
    String? title,
    String? artist,
    String? artworkUri,
    Map<String, Object?>? extras,
  }) => PlaybackSource(
    kind: kind,
    key: key ?? this.key,
    uri: uri ?? this.uri,
    title: title ?? this.title,
    artist: artist ?? this.artist,
    album: album,
    artworkUri: artworkUri ?? this.artworkUri,
    trackId: trackId,
    stationId: stationId,
    episodeId: episodeId,
    isLive: isLive,
    extras: extras ?? this.extras,
  );

  bool get isLocal => !uri.startsWith('http://') && !uri.startsWith('https://');

  @override
  bool operator ==(Object other) =>
      other is PlaybackSource && other.key == key && other.uri == uri;

  @override
  int get hashCode => Object.hash(key, uri);
}
