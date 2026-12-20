/// Background-capable audio handler: just_audio + audio_service.
///
/// Owns the [AudioPlayer], the play queue, repeat/shuffle state and the
/// sleep timer. Media controls (lock screen, notification, BT buttons) are
/// forwarded here by audio_service; in-app UI talks to this handler too.
library;

import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:drift/drift.dart' show Value;
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart' show BehaviorSubject, ValueStream;

import '../../core/services/prefs_service.dart';
import '../db/app_database.dart';
import 'media_library.dart';
import 'playback_source.dart';
import 'queue_navigation.dart';

/// Repeat modes (mirrors PrefsService.kRepeatMode values).
enum RepeatMode { off, all, one }

/// Outcome of loading a queue item into the player.
enum _Load {
  ok,
  failed,

  /// A newer load (another Next tap, a new queue) started meanwhile; this
  /// one was interrupted on purpose and must not report anything.
  superseded,
}

class AudioPlaybackHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  AudioPlaybackHandler({
    required this._player,
    required this._db,
    required this._prefs,
  }) {
    _bindPlayer();
  }

  final AudioPlayer _player;
  final AppDatabase _db;
  final PrefsService _prefs;

  final List<PlaybackSource> _queue = [];
  int _queueIndex = -1;

  PlaybackSource? get current =>
      (_queueIndex >= 0 && _queueIndex < _queue.length)
      ? _queue[_queueIndex]
      : null;

  /// In-app view of the queue (audio_service's `queue` is a BehaviorSubject).
  List<PlaybackSource> get queueSources => List.unmodifiable(_queue);
  int get queueIndex => _queueIndex;

  RepeatMode repeatMode = RepeatMode.off;
  bool shuffleEnabled = false;

  // ------------------------------------------------------------ UI streams

  Stream<PlayerState> get playerStateStream => _player.playerStateStream;
  Stream<Duration> get positionStream => _player.positionStream;
  Stream<Duration?> get durationStream => _player.durationStream;
  Stream<double> get speedStream => _player.speedStream;
  Stream<double> get volumeStream => _player.volumeStream;
  Duration get position => _player.position;
  Duration? get duration => _player.duration;
  bool get isPlaying => _player.playing;
  double get speed => _player.speed;
  double get volume => _player.volume;

  /// Live radio lists behave like a dial: Next / Previous wrap around.
  bool get _wraps => (current?.isLive ?? false) || repeatMode == RepeatMode.all;

  /// Whether Next would go anywhere (a single live station has no "next").
  bool get canSkipNext {
    final src = current;
    if (src == null) return false;
    if (src.isLive) return _queue.length > 1;
    return nextIndex(_queueIndex, _queue.length, wrap: _wraps) != null;
  }

  /// Previous on a track restarts it, so it is always available there.
  bool get canSkipPrevious {
    final src = current;
    if (src == null) return false;
    return src.isLive ? _queue.length > 1 : true;
  }

  /// Live stream title from ICY metadata (internet radio), null otherwise.
  Stream<String?> get icyTitleStream => _player.icyMetadataStream.map((m) {
    final t = m?.info?.title?.trim();
    return (t == null || t.isEmpty) ? null : t;
  });

  /// Last error message from loading a source (null after a good load).
  final StreamController<String?> _errors =
      StreamController<String?>.broadcast();
  Stream<String?> get errorStream => _errors.stream;

  /// One-off information for the user that is not an error state (e.g.
  /// "Skipped 2 stations that didn't respond").
  final StreamController<String> _notices =
      StreamController<String>.broadcast();
  Stream<String> get noticeStream => _notices.stream;

  /// Incremented on every load; a load that finishes after a newer one
  /// started is discarded (rapid Next taps, a new queue mid-load).
  int _loadToken = 0;

  /// When the sleep timer fires (null when off).
  DateTime? sleepTimerEndsAt;

  // ------------------------------------------------------------ live streams

  /// True while a dropped live stream is being re-opened.
  final StreamController<bool> _reconnecting =
      StreamController<bool>.broadcast();
  Stream<bool> get reconnectingStream => _reconnecting.stream;
  bool isReconnecting = false;
  bool _loadingSource = false;

  void _setReconnecting(bool v) {
    if (isReconnecting == v) return;
    isReconnecting = v;
    _reconnecting.add(v);
  }

  /// Live radio dropped (network change, server hiccup): re-open it with
  /// back-off, up to five times, as long as the user is still on it.
  Future<void> _reconnect() async {
    final src = current;
    if (src == null || !src.isLive || isReconnecting) return;
    _setReconnecting(true);
    try {
      for (var attempt = 1; attempt <= 5; attempt++) {
        await Future<void>.delayed(Duration(seconds: 2 * attempt));
        if (current?.key != src.key || _stoppedByUser) return;
        final result = await _playIndex(_queueIndex, reportErrors: false);
        if (result != _Load.failed) return;
      }
      _errors.add('Lost the connection to "${src.title}"');
    } finally {
      _setReconnecting(false);
    }
  }

  bool _stoppedByUser = false;

  /// Replaces the current item's display data (e.g. the Radiko programme
  /// that is on air now) without touching playback.
  void updateCurrentDisplay({
    String? title,
    String? artist,
    String? artworkUri,
    Map<String, Object?>? extras,
  }) {
    final src = current;
    if (src == null) return;
    final updated = src.copyWith(
      title: title,
      artist: artist,
      artworkUri: artworkUri,
      extras: extras == null ? null : {...src.extras, ...extras},
    );
    _queue[_queueIndex] = updated;
    mediaItem.add(_mediaItemFor(updated));
    _emitQueue();
  }

  /// Set while a live radio recording is active (recorder writes the stream).
  final StreamController<PlaybackSource?> recordingSource =
      StreamController<PlaybackSource?>.broadcast();

  Timer? _sleepTimer;
  StreamSubscription<PlayerState>? _playerStateSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<int?>? _currentIndexSub;
  StreamSubscription<PlaybackEvent>? _eventSub;

  // ------------------------------------------------------------ lifecycle

  Future<void> init() async {
    await _restoreRepeatMode();
    final speed = _prefs.getDouble(PrefsService.kSpeed, fallback: 1.0);
    if (speed != 1.0) {
      try {
        await _player.setSpeed(speed);
      } catch (_) {
        /* unsupported speed on this device: keep 1.0 */
      }
    }
    final volume = _prefs.getDouble(PrefsService.kVolume, fallback: 1.0);
    if (volume != 1.0) await _player.setVolume(volume.clamp(0.0, 1.0));
    _emitQueue();
    playbackState.add(
      playbackState.value.copyWith(
        controls: _controls(_player.playing),
        systemActions: _systemActions,
        androidCompactActionIndices: const [0, 1, 3],
      ),
    );
  }

  /// Lock screen, notification, Control Center, CarPlay and Android Auto
  /// buttons. Episodes and long files get −10 s / +30 s instead of
  /// previous / next (the intervals are set in AudioServiceConfig);
  /// everything else gets previous / next.
  List<MediaControl> _controls(bool playing) {
    final src = current;
    final skips =
        src != null &&
        !src.isLive &&
        (src.kind == PlaybackKind.episode ||
            (_player.duration ?? Duration.zero) >= const Duration(minutes: 20));
    return [
      skips ? MediaControl.rewind : MediaControl.skipToPrevious,
      if (playing) MediaControl.pause else MediaControl.play,
      MediaControl.stop,
      skips ? MediaControl.fastForward : MediaControl.skipToNext,
    ];
  }

  /// Live streams can't seek, so no scrubber on the lock screen for them.
  Set<MediaAction> get _systemActions => (current?.isLive ?? false)
      ? const {MediaAction.playPause}
      : const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
          MediaAction.playPause,
        };

  Future<void> shutdown() async {
    _sleepTimer?.cancel();
    await _playerStateSub?.cancel();
    await _positionSub?.cancel();
    await _currentIndexSub?.cancel();
    await _eventSub?.cancel();
    await _reconnecting.close();
    await recordingSource.close();
    await _errors.close();
    await _notices.close();
    await _player.dispose();
  }

  void _bindPlayer() {
    _playerStateSub = _player.playerStateStream.listen((state) {
      final processing = state.processingState;
      // Only on reaching the end: a pause while completed emits again.
      if (processing == ProcessingState.completed &&
          _lastProcessing != ProcessingState.completed) {
        unawaited(_onCompleted());
      }
      _lastProcessing = processing;
      playbackState.add(
        playbackState.value.copyWith(
          playing: state.playing,
          processingState: switch (processing) {
            ProcessingState.idle => AudioProcessingState.idle,
            ProcessingState.loading => AudioProcessingState.loading,
            ProcessingState.buffering => AudioProcessingState.buffering,
            ProcessingState.ready => AudioProcessingState.ready,
            ProcessingState.completed => AudioProcessingState.completed,
          },
          updatePosition: _player.position,
          speed: _player.speed,
          controls: _controls(state.playing),
          systemActions: _systemActions,
          androidCompactActionIndices: const [0, 1, 3],
        ),
      );
    });

    // Persist position every ~5s while playing (cheap upsert).
    _positionSub = _player.positionStream.listen((pos) {
      final src = current;
      if (src == null || src.isLive || !_player.playing) return;
      // The end position of a finished item must not be saved over the
      // reset in _onCompleted.
      if (_player.processingState == ProcessingState.completed) return;
      final ms = pos.inMilliseconds;
      if ((ms - _lastSavedPosMs).abs() < 5000) return;
      _lastSavedPosMs = ms;
      unawaited(_savePosition(src.key, ms));
      // The episode row only needs minutes for its "12 min left" label.
      final episodeId = src.episodeId;
      if (src.kind == PlaybackKind.episode && episodeId != null) {
        final minute = ms ~/ 60000;
        if (minute != _lastEpisodeMinute) {
          _lastEpisodeMinute = minute;
          unawaited(
            (_db.update(_db.episodes)..where((e) => e.id.equals(episodeId)))
                .write(EpisodesCompanion(positionMs: Value(ms))),
          );
        }
      }
    });

    // Live streams that drop raise errors here: reconnect.
    _eventSub = _player.playbackEventStream.listen(
      (_) {},
      onError: (Object e, StackTrace _) {
        if (!_loadingSource && (current?.isLive ?? false)) {
          unawaited(_reconnect());
        }
      },
    );

    // Keep the queue MediaItem list in sync with the current source.
    _currentIndexSub = _player.currentIndexStream.listen((_) => _emitQueue());
  }

  int _lastSavedPosMs = -1;
  ProcessingState? _lastProcessing;
  int _lastEpisodeMinute = -1;

  Future<void> _savePosition(String key, int ms) async {
    await (_db
        .into(_db.playbackPositions)
        .insertOnConflictUpdate(
          PlaybackPositionsCompanion.insert(
            key: key,
            positionMs: Value(ms),
            updatedMs: Value(DateTime.now().millisecondsSinceEpoch),
          ),
        ));
  }

  Future<int?> _loadPosition(String key) async {
    final row = await (_db.select(
      _db.playbackPositions,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.positionMs;
  }

  // ------------------------------------------------------------ queue

  /// Replace the whole queue and start playing [index].
  Future<void> setQueue(List<PlaybackSource> sources, {int index = 0}) async {
    _queue
      ..clear()
      ..addAll(sources);
    await _playIndex(index.clamp(0, _queue.isEmpty ? 0 : _queue.length - 1));
  }

  /// Loads a queue without starting playback (cold-start restore). The
  /// current item is loaded into the player paused at its saved position.
  Future<void> loadQueue(List<PlaybackSource> sources, {int index = 0}) async {
    _queue
      ..clear()
      ..addAll(sources);
    if (_queue.isEmpty) {
      _queueIndex = -1;
      _emitQueue();
      await _persistQueue();
      return;
    }
    _queueIndex = index.clamp(0, _queue.length - 1);
    final src = _queue[_queueIndex];
    _lastSavedPosMs = -1;
    _lastEpisodeMinute = -1;
    final token = ++_loadToken;

    final position = await _loadPosition(src.key);
    if (token != _loadToken) return; // the user started something else
    final start = (src.isLive || position == null || position <= 0)
        ? Duration.zero
        : Duration(milliseconds: position);
    try {
      if (src.isLocal) {
        await _player.setFilePath(src.uri);
      } else {
        await _player.setUrl(src.uri);
      }
      if (start > Duration.zero) await _player.seek(start);
    } catch (_) {
      // Leave the queue loaded; UI can retry playback.
    }
    mediaItem.add(_mediaItemFor(src));
    _emitQueue();
    await _persistQueue();
  }

  Future<void> enqueue(PlaybackSource source) async {
    _queue.add(source);
    _emitQueue();
    if (_queueIndex < 0) await _playIndex(_queue.length - 1);
  }

  Future<void> removeAt(int index) async {
    if (index < 0 || index >= _queue.length) return;
    _queue.removeAt(index);
    if (index < _queueIndex) {
      _queueIndex--;
    } else if (index == _queueIndex) {
      // Current item removed: play the next one at the same slot.
      if (_queueIndex >= _queue.length) {
        await stopPlayback();
        return;
      }
      await _playIndex(_queueIndex);
    }
    _emitQueue();
    unawaited(_persistQueue());
  }

  Future<void> move(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    final src = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, src);
    if (_queueIndex == oldIndex) {
      _queueIndex = newIndex;
    } else if (oldIndex < _queueIndex && newIndex >= _queueIndex) {
      _queueIndex--;
    } else if (oldIndex > _queueIndex && newIndex <= _queueIndex) {
      _queueIndex++;
    }
    _emitQueue();
    unawaited(_persistQueue());
  }

  Future<void> clearQueue() async {
    _queue.clear();
    _queueIndex = -1;
    await stopPlayback();
    _emitQueue();
    await _persistQueue();
  }

  Future<void> _restoreRepeatMode() async {
    repeatMode = RepeatMode.values.firstWhere(
      (m) => m.name == _prefs.getString(PrefsService.kRepeatMode),
      orElse: () => RepeatMode.off,
    );
  }

  void _emitQueue() {
    queue.add([for (final s in _queue) _mediaItemFor(s)]);
  }

  /// Builds the lock-screen / notification item for [src]. Local cover art
  /// (cached by the scanner) must be a `file://` URI, not a bare path.
  static MediaItem _mediaItemFor(PlaybackSource src) => MediaItem(
    id: src.key,
    title: src.title.isEmpty ? src.uri.split('/').last : src.title,
    artist: src.artist,
    album: src.album,
    artUri: artUriFor(src.artworkUri),
    // Lock screen / CarPlay show "LIVE" and hide the scrubber.
    isLive: src.isLive,
    extras: {
      'kind': src.kind.name,
      'live': src.isLive,
      for (final e in src.extras.entries)
        if (e.value != null) e.key: e.value,
    },
  );

  /// `http(s)://` and `file://` strings are parsed as-is; anything else is
  /// treated as a local file path.
  static Uri? artUriFor(String? artwork) {
    if (artwork == null || artwork.isEmpty) return null;
    if (artwork.startsWith('http://') ||
        artwork.startsWith('https://') ||
        artwork.startsWith('file://') ||
        artwork.startsWith('content://')) {
      return Uri.parse(artwork);
    }
    return Uri.file(artwork);
  }

  Future<void> _persistQueue() async {
    await _prefs.setStringList(
      PrefsService.kQueueKeys,
      _queue.map((s) => s.key).toList(),
    );
    await _prefs.setInt(PrefsService.kQueueIndex, _queueIndex);
  }

  /// Restores queue keys + index. Resolving keys back to [PlaybackSource]
  /// happens in AudioSessionController (needs DB lookups).
  Future<({List<String> keys, int index})> readPersistedQueue() async => (
    keys: _prefs.getStringList(PrefsService.kQueueKeys),
    index: _prefs.getInt(PrefsService.kQueueIndex, fallback: -1),
  );

  // ------------------------------------------------------------ playback

  Future<_Load> _playIndex(int index, {bool reportErrors = true}) async {
    if (_queue.isEmpty || index < 0 || index >= _queue.length) {
      return _Load.failed;
    }
    _stoppedByUser = false;
    _queueIndex = index;
    final src = _queue[index];
    _lastSavedPosMs = -1;
    _lastEpisodeMinute = -1;
    final token = ++_loadToken;
    // Show what is loading right away (Next feels instant, even on a slow
    // stream); a failed load below flags it as an error.
    mediaItem.add(_mediaItemFor(src));
    _emitQueue();

    final position = await _loadPosition(src.key);
    if (token != _loadToken) return _Load.superseded;
    final start = (src.isLive || position == null || position <= 0)
        ? Duration.zero
        : Duration(milliseconds: position);

    _loadingSource = true;
    try {
      final duration = src.isLocal
          ? await _player.setFilePath(src.uri)
          : await _player.setUrl(src.uri);
      if (start > Duration.zero && _resumes(src, duration)) {
        await _player.seek(start);
      }
    } catch (e) {
      // Interrupted by a newer load: not an error the user should see.
      if (token != _loadToken) return _Load.superseded;
      _loadingSource = false;
      if (!reportErrors) return _Load.failed;
      _showLoadError(src, 'Could not play "${src.title}": ${_shortError(e)}');
      return _Load.failed;
    }
    if (token != _loadToken) return _Load.superseded;
    _loadingSource = false;
    _errors.add(null);

    unawaited(_player.play());
    unawaited(_persistQueue());
    unawaited(_markPlayed(src));
    return _Load.ok;
  }

  /// Songs start from the top when picked again; episodes and long files
  /// (recordings, audiobooks, mixes) carry on where they stopped.
  static bool _resumes(PlaybackSource src, Duration? duration) =>
      src.kind != PlaybackKind.track ||
      (duration != null && duration >= const Duration(minutes: 20));

  void _showLoadError(PlaybackSource src, String message) {
    mediaItem.add(_mediaItemFor(src));
    _emitQueue();
    playbackState.add(
      playbackState.value.copyWith(
        processingState: AudioProcessingState.error,
        playing: false,
      ),
    );
    _errors.add(message);
  }

  /// Next / Previous. In a list of live stations a station that doesn't
  /// answer is skipped (the dial keeps turning) until one plays or every
  /// station was tried once.
  Future<void> _skip({required bool forward}) async {
    final src = current;
    if (src == null || _queue.isEmpty) return;
    final live = src.isLive;
    if (live && _queue.length < 2) return;
    final wrap = _wraps;
    final attempts = live ? _queue.length - 1 : 1;
    final skipped = <String>[];
    var index = _queueIndex;
    for (var i = 0; i < attempts; i++) {
      final target = forward
          ? nextIndex(index, _queue.length, wrap: wrap)
          : previousIndex(index, _queue.length, wrap: wrap);
      if (target == null) return;
      index = target;
      final title = _queue[target].title;
      final result = await _playIndex(target, reportErrors: !live);
      switch (result) {
        case _Load.superseded:
          return;
        case _Load.ok:
          if (skipped.isNotEmpty) {
            _notices.add(
              skipped.length == 1
                  ? 'Skipped "${skipped.single}": it didn\'t respond'
                  : 'Skipped ${skipped.length} stations that didn\'t respond',
            );
          }
          return;
        case _Load.failed:
          if (!live) return; // tracks report their own error
          skipped.add(title);
      }
    }
    // Every other station failed: stay on the last one tried, in error.
    final last = current;
    if (last != null) {
      _showLoadError(
        last,
        'None of the other stations in this list could be reached',
      );
    }
  }

  Future<void> _markPlayed(PlaybackSource src) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    switch (src.kind) {
      case PlaybackKind.track:
        if (src.trackId != null) {
          final row = await (_db.select(
            _db.tracks,
          )..where((t) => t.id.equals(src.trackId!))).getSingleOrNull();
          if (row != null) {
            await (_db.update(
              _db.tracks,
            )..where((t) => t.id.equals(row.id))).write(
              TracksCompanion(
                playCount: Value(row.playCount + 1),
                lastPlayedMs: Value(now),
              ),
            );
          }
        }
      case PlaybackKind.station:
        if (src.stationId != null) {
          final row = await (_db.select(
            _db.stations,
          )..where((t) => t.id.equals(src.stationId!))).getSingleOrNull();
          if (row != null) {
            await (_db.update(_db.stations)..where((t) => t.id.equals(row.id)))
                .write(StationsCompanion(lastPlayedMs: Value(now)));
          }
        }
      case PlaybackKind.episode:
        break; // position handled by position stream
    }
  }

  /// A track or episode that played to the end starts from the beginning
  /// next time, and a finished episode counts as played.
  Future<void> _resetFinished(PlaybackSource src) async {
    await _savePosition(src.key, 0);
    final episodeId = src.episodeId;
    if (src.kind == PlaybackKind.episode && episodeId != null) {
      await (_db.update(_db.episodes)..where((e) => e.id.equals(episodeId)))
          .write(
            const EpisodesCompanion(
              positionMs: Value(0),
              completed: Value(true),
            ),
          );
    }
  }

  Future<void> _onCompleted() async {
    // A live stream never "ends": the server dropped it.
    if (current?.isLive ?? false) {
      await _reconnect();
      return;
    }
    final finished = current;
    if (finished != null) await _resetFinished(finished);
    if (sleepAtEndOfItem) {
      sleepAtEndOfItem = false;
      await _player.pause();
      await _player.seek(Duration.zero);
      return;
    }
    switch (repeatMode) {
      case RepeatMode.one:
        await _player.seek(Duration.zero);
        await _player.play();
        return;
      case RepeatMode.all:
      case RepeatMode.off:
        break;
    }
    if (_queueIndex + 1 < _queue.length) {
      await _playIndex(_queueIndex + 1);
    } else if (repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      await _playIndex(0);
    } else {
      await stopPlayback();
    }
  }

  // ------------------------------------------------------------ commands

  Future<void> playSource(
    PlaybackSource source, {
    List<PlaybackSource>? queue,
  }) async {
    if (queue != null) {
      await setQueue(
        queue,
        index: queue.indexWhere((s) => s.key == source.key),
      );
      return;
    }
    final i = _queue.indexWhere((s) => s.key == source.key);
    if (i >= 0) {
      await _playIndex(i);
    } else {
      await setQueue([source]);
    }
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() async {
    _stoppedByUser = true;
    _loadToken++; // a load still in flight must not start playing
    await _player.stop();
    cancelSleepTimer();
  }

  Future<void> stopPlayback() async {
    _stoppedByUser = true;
    _loadToken++;
    await _player.stop();
    _queueIndex = -1;
    mediaItem.add(null);
    cancelSleepTimer();
  }

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  /// Back 10 s (Now Playing, and rewind buttons on headsets and in cars).
  @override
  Future<void> rewind() => _seekBy(const Duration(seconds: -10));

  /// Forward 30 s.
  @override
  Future<void> fastForward() => _seekBy(const Duration(seconds: 30));

  Future<void> _seekBy(Duration offset) async {
    if (current?.isLive ?? true) return;
    final duration = _player.duration;
    var target = _player.position + offset;
    if (target < Duration.zero) target = Duration.zero;
    if (duration != null && target > duration) target = duration;
    await _player.seek(target);
  }

  @override
  Future<void> skipToNext() => _skip(forward: true);

  @override
  Future<void> skipToPrevious() async {
    final src = current;
    if (src == null) return;
    // Tracks / episodes: restart unless we're at the very beginning.
    if (!src.isLive) {
      final atStart = _queueIndex == 0 && repeatMode != RepeatMode.all;
      if (_player.position.inSeconds > 3 || atStart) {
        await _player.seek(Duration.zero);
        return;
      }
    }
    await _skip(forward: false);
  }

  @override
  Future<void> skipToQueueItem(int index) => _playIndex(index);

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    switch (repeatMode) {
      case AudioServiceRepeatMode.none:
        await setRepeatModeInternal(RepeatMode.off);
      case AudioServiceRepeatMode.one:
        await setRepeatModeInternal(RepeatMode.one);
      case AudioServiceRepeatMode.all:
      case AudioServiceRepeatMode.group:
        await setRepeatModeInternal(RepeatMode.all);
    }
  }

  Future<void> setRepeatModeInternal(RepeatMode mode) async {
    repeatMode = mode;
    await _prefs.setString(PrefsService.kRepeatMode, mode.name);
  }

  @override
  Future<void> setSpeed(double speed) async {
    await _player.setSpeed(speed);
    await _prefs.setDouble(PrefsService.kSpeed, speed);
  }

  /// App volume (0..1), on top of the device volume. Remembered unless
  /// [persist] is false (while a slider is being dragged).
  Future<void> setVolume(double volume, {bool persist = true}) async {
    final v = volume.clamp(0.0, 1.0);
    await _player.setVolume(v);
    if (persist) await _prefs.setDouble(PrefsService.kVolume, v);
  }

  /// Inserts [source] right after the current item ("Play next").
  Future<void> playNext(PlaybackSource source) async {
    if (_queueIndex < 0 || _queue.isEmpty) {
      await setQueue([source]);
      return;
    }
    _queue.insert(_queueIndex + 1, source);
    _emitQueue();
    unawaited(_persistQueue());
  }

  /// Shuffles everything after the current item.
  Future<void> shuffleUpcoming() async {
    if (_queueIndex < 0 || _queueIndex >= _queue.length - 1) return;
    final upcoming = _queue.sublist(_queueIndex + 1)..shuffle(Random());
    _queue
      ..removeRange(_queueIndex + 1, _queue.length)
      ..addAll(upcoming);
    shuffleEnabled = true;
    _emitQueue();
    unawaited(_persistQueue());
  }

  /// Keeps the live queue in sync after file-manager operations:
  /// `old path -> new path` updates the item, `old path -> null` removes it.
  Future<void> syncPaths(Map<String, String?> changes) async {
    if (changes.isEmpty) return;
    for (var i = _queue.length - 1; i >= 0; i--) {
      final src = _queue[i];
      if (!src.isLocal || !changes.containsKey(src.uri)) continue;
      final newPath = changes[src.uri];
      if (newPath == null) {
        await removeAt(i);
      } else {
        _queue[i] = src.copyWith(
          key: src.kind == PlaybackKind.track ? 'track:$newPath' : src.key,
          uri: newPath,
        );
      }
    }
    _emitQueue();
    unawaited(_persistQueue());
  }

  /// Retries the current item (after a network error).
  Future<void> retryCurrent() async {
    if (_queueIndex >= 0 && _queueIndex < _queue.length) {
      await _playIndex(_queueIndex);
    }
  }

  static String _shortError(Object e) {
    final s = '$e';
    return s.length > 120 ? '${s.substring(0, 120)}…' : s;
  }

  // ------------------------------------------------------------ sleep timer

  static const _sleepFade = Duration(seconds: 10);

  /// Bumped whenever the sleep timer changes, so a fade in progress stops.
  int _sleepGeneration = 0;

  void startSleepTimer(Duration duration) {
    _sleepTimer?.cancel();
    sleepAtEndOfItem = false;
    final generation = ++_sleepGeneration;
    final endsAt = DateTime.now().add(duration).millisecondsSinceEpoch;
    sleepTimerEndsAt = DateTime.now().add(duration);
    // The volume fades out over the last 10 seconds instead of cutting off.
    final fadeStart = duration > _sleepFade
        ? duration - _sleepFade
        : Duration.zero;
    _sleepTimer = Timer(fadeStart, () async {
      await _fadeOutAndPause(generation);
      if (generation != _sleepGeneration) return;
      sleepTimerEndsAt = null;
      await _prefs.remove(PrefsService.kSleepTimerEndsAt);
    });
    unawaited(_prefs.setInt(PrefsService.kSleepTimerEndsAt, endsAt));
  }

  Future<void> _fadeOutAndPause(int generation) async {
    final volume = _player.volume;
    const steps = 20;
    final step = _sleepFade ~/ steps;
    try {
      for (var i = steps - 1; i >= 0; i--) {
        if (generation != _sleepGeneration || !_player.playing) return;
        await _player.setVolume(volume * i / steps);
        await Future<void>.delayed(step);
      }
      if (generation == _sleepGeneration) await pause();
    } finally {
      await _player.setVolume(volume);
    }
  }

  /// Sleep timer option: pause when the current track or episode ends.
  bool sleepAtEndOfItem = false;

  void sleepAtEnd() {
    cancelSleepTimer();
    sleepAtEndOfItem = true;
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepGeneration++;
    sleepTimerEndsAt = null;
    sleepAtEndOfItem = false;
    unawaited(_prefs.remove(PrefsService.kSleepTimerEndsAt));
  }

  // ------------------------------------------------------------ cars

  /// The browse tree for Android Auto and CarPlay. Set in main() once the
  /// providers exist; until then cars see an empty library.
  MediaLibrary? library;

  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) async => await library?.children(parentMediaId) ?? const [];

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(
    String parentMediaId,
  ) =>
      library?.changes(parentMediaId) ??
      BehaviorSubject.seeded(<String, dynamic>{});

  @override
  Future<MediaItem?> getMediaItem(String mediaId) async =>
      library?.item(mediaId);

  @override
  Future<List<MediaItem>> search(
    String query, [
    Map<String, dynamic>? extras,
  ]) async => await library?.search(query) ?? const [];

  /// A tap in a car's browse list (or the CarPlay list template).
  @override
  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    final r = await library?.resolvePlay(mediaId);
    if (r == null) {
      _errors.add('That item is no longer in your library');
      return;
    }
    await setQueue(r.queue, index: r.index);
  }

  /// "Hey Google, play (something) on ProjectAudio". An empty query means
  /// "play something": resume what was playing.
  @override
  Future<void> playFromSearch(
    String query, [
    Map<String, dynamic>? extras,
  ]) async {
    final hits = query.trim().isEmpty
        ? const <MediaItem>[]
        : await search(query);
    if (hits.isNotEmpty) return playFromMediaId(hits.first.id);
    if (current != null) return play();
    final r = await library?.resolvePlay(
      MediaLibrary.playableId(MediaLibrary.recent, ''),
    );
    if (r != null) await setQueue(r.queue, index: r.index);
  }

  // ------------------------------------------------------------ recording

  /// The source currently being recorded (or null).
  Stream<PlaybackSource?> get recordingStream => recordingSource.stream;

  void setRecordingSource(PlaybackSource? source) {
    recordingSource.add(source);
  }
}
