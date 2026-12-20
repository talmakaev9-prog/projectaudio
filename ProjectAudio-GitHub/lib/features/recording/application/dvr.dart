/// Scheduled recordings ("DVR").
///
/// Radiko stations with timefree: the programme is saved *after* it has
/// aired, from the timefree replay (whole show, from its first second, even
/// if the app was closed during the broadcast; Radiko keeps a week).
/// Other stations (no timefree, your own streams, Radio Browser): recorded
/// live by the [RadioRecorder] between the start and end time — the app has
/// to be running then (a notification keeps it alive from 10 minutes
/// before).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../../core/services/background_work.dart';
import '../../../core/services/prefs_service.dart';
import '../../../core/utils/filename.dart';
import '../../../data/audio/playback_source.dart';
import '../../../data/remote/radiko_api.dart';
import '../../../main.dart'
    show
        prefsProvider,
        radikoApiProvider,
        recordingRepositoryProvider,
        storageServiceProvider;
import '../../music/application/music_providers.dart'
    show scanControllerProvider;
import 'recorder.dart';

enum DvrStatus { scheduled, recording, saving, done, failed }

class DvrEntry {
  const DvrEntry({
    required this.id,
    required this.stationName,
    required this.title,
    required this.startsAt,
    required this.endsAt,
    this.radikoStationId,
    this.streamUrl,
    this.ft,
    this.to,
    this.timefree = false,
    this.status = DvrStatus.scheduled,
    this.path,
    this.message,
    this.progress,
  });

  final String id;
  final String stationName;
  final String title;

  /// Epoch ms.
  final int startsAt;
  final int endsAt;

  /// Radiko station (live or timefree) …
  final String? radikoStationId;

  /// … or any other live stream URL.
  final String? streamUrl;

  /// Radiko timefree range (`YYYYMMDDHHmmss`, JST) when [timefree].
  final String? ft;
  final String? to;

  /// Save from timefree after the programme ends (no live recording).
  final bool timefree;

  final DvrStatus status;
  final String? path;
  final String? message;

  /// 0..1 while saving from timefree.
  final double? progress;

  DateTime get start => DateTime.fromMillisecondsSinceEpoch(startsAt);
  DateTime get end => DateTime.fromMillisecondsSinceEpoch(endsAt);

  bool get finished => status == DvrStatus.done || status == DvrStatus.failed;

  DvrEntry copyWith({
    DvrStatus? status,
    String? path,
    String? Function()? message,
    double? Function()? progress,
  }) => DvrEntry(
    id: id,
    stationName: stationName,
    title: title,
    startsAt: startsAt,
    endsAt: endsAt,
    radikoStationId: radikoStationId,
    streamUrl: streamUrl,
    ft: ft,
    to: to,
    timefree: timefree,
    status: status ?? this.status,
    path: path ?? this.path,
    message: message != null ? message() : this.message,
    progress: progress != null ? progress() : this.progress,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'stationName': stationName,
    'title': title,
    'startsAt': startsAt,
    'endsAt': endsAt,
    'radikoStationId': radikoStationId,
    'streamUrl': streamUrl,
    'ft': ft,
    'to': to,
    'timefree': timefree,
    // In-progress work restarts as "scheduled" after an app restart.
    'status': (status == DvrStatus.recording || status == DvrStatus.saving)
        ? DvrStatus.scheduled.name
        : status.name,
    'path': path,
    'message': message,
  };

  static DvrEntry? fromJson(Object? j) {
    if (j is! Map) return null;
    final s = j['startsAt'], e = j['endsAt'];
    if (s is! int || e is! int) return null;
    String? str(String k) => j[k] is String ? j[k] as String : null;
    return DvrEntry(
      id: '${j['id']}',
      stationName: str('stationName') ?? 'Radio',
      title: str('title') ?? '',
      startsAt: s,
      endsAt: e,
      radikoStationId: str('radikoStationId'),
      streamUrl: str('streamUrl'),
      ft: str('ft'),
      to: str('to'),
      timefree: j['timefree'] == true,
      status: DvrStatus.values.firstWhere(
        (x) => x.name == j['status'],
        orElse: () => DvrStatus.scheduled,
      ),
      path: str('path'),
      message: str('message'),
    );
  }
}

/// What to do with [e] at [now] (pure; unit-tested).
enum DvrAction { none, startLive, stopLive, saveTimefree, missed, expired }

DvrAction dvrActionFor(DvrEntry e, DateTime now, {required bool recorderBusy}) {
  final t = now.millisecondsSinceEpoch;
  switch (e.status) {
    case DvrStatus.done:
    case DvrStatus.failed:
    case DvrStatus.saving:
      return DvrAction.none;
    case DvrStatus.recording:
      return t >= e.endsAt ? DvrAction.stopLive : DvrAction.none;
    case DvrStatus.scheduled:
      if (e.timefree) {
        if (t > e.endsAt + const Duration(days: 7).inMilliseconds) {
          return DvrAction.expired;
        }
        // Give Radiko a few minutes to publish the replay.
        return t >= e.endsAt + const Duration(minutes: 3).inMilliseconds
            ? DvrAction.saveTimefree
            : DvrAction.none;
      }
      if (t >= e.endsAt) return DvrAction.missed;
      if (t >= e.startsAt && !recorderBusy) return DvrAction.startLive;
      return DvrAction.none;
  }
}

List<DvrEntry> decodeDvr(String? raw) {
  if (raw == null || raw.isEmpty) return const [];
  try {
    final list = jsonDecode(raw);
    if (list is! List) return const [];
    return [for (final e in list) ?DvrEntry.fromJson(e)];
  } catch (_) {
    return const [];
  }
}

class DvrNotifier extends Notifier<List<DvrEntry>> {
  Timer? _timer;
  String? _liveId;
  final _saving = <String>{};

  @override
  List<DvrEntry> build() {
    ref.onDispose(() => _timer?.cancel());
    try {
      return decodeDvr(
        ref.read(prefsProvider).getString(PrefsService.kDvrSchedule),
      );
    } catch (_) {
      return const [];
    }
  }

  /// Checks the schedule now and every 20 s while the app runs.
  void start() {
    _timer?.cancel();
    unawaited(_tick());
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _tick());
  }

  Future<void> _save() async {
    try {
      await ref
          .read(prefsProvider)
          .setString(
            PrefsService.kDvrSchedule,
            jsonEncode([for (final e in state) e.toJson()]),
          );
    } catch (_) {}
  }

  void _set(String id, DvrEntry Function(DvrEntry) f) {
    state = [for (final e in state) e.id == id ? f(e) : e];
    unawaited(_save());
  }

  DvrEntry? byId(String id) {
    for (final e in state) {
      if (e.id == id) return e;
    }
    return null;
  }

  /// The DVR entry for a Radiko programme, if any.
  DvrEntry? forProgramme(String stationId, RadikoProgramme prog) {
    for (final e in state) {
      if (e.radikoStationId == stationId && e.startsAt == prog.startsAt)
        return e;
    }
    return null;
  }

  // ---------------------------------------------------------------- adding

  /// "Record show" from the Radiko schedule: past, on air or upcoming.
  /// Timefree stations are saved after the show ends (complete programme);
  /// others are recorded live.
  Future<DvrEntry?> recordShow(
    RadikoStation station,
    RadikoProgramme prog,
  ) async {
    final start = prog.startsAt, end = prog.endsAt;
    if (start == null || end == null) return null;
    final existing = forProgramme(station.id, prog);
    if (existing != null && !existing.finished) return existing;
    final useTimefree = station.timefree && prog.ft != null && prog.to != null;
    final e = DvrEntry(
      id: 'dvr-${DateTime.now().microsecondsSinceEpoch}',
      stationName: station.name,
      title: prog.title,
      startsAt: start,
      endsAt: end,
      radikoStationId: station.id,
      ft: prog.ft,
      to: prog.to,
      timefree: useTimefree,
    );
    state = [...state.where((x) => x.id != existing?.id), e];
    await _save();
    unawaited(_tick());
    return e;
  }

  /// Timer for any live stream (your own station, Radio Browser, or Radiko
  /// without timefree).
  Future<void> addTimer({
    required String stationName,
    required String title,
    required DateTime start,
    required Duration length,
    String? streamUrl,
    String? radikoStationId,
  }) async {
    state = [
      ...state,
      DvrEntry(
        id: 'dvr-${DateTime.now().microsecondsSinceEpoch}',
        stationName: stationName,
        title: title,
        startsAt: start.millisecondsSinceEpoch,
        endsAt: start.add(length).millisecondsSinceEpoch,
        streamUrl: streamUrl,
        radikoStationId: radikoStationId,
      ),
    ];
    await _save();
    unawaited(_tick());
  }

  Future<void> remove(String id) async {
    if (_liveId == id) {
      _liveId = null;
      await ref.read(radioRecorderProvider.notifier).stop();
    }
    state = [
      for (final e in state)
        if (e.id != id) e,
    ];
    await _save();
    await _updateKeepAlive();
  }

  Future<void> clearFinished() async {
    state = [
      for (final e in state)
        if (!e.finished) e,
    ];
    await _save();
  }

  // ---------------------------------------------------------------- running

  Future<void> _tick() async {
    final now = DateTime.now();
    final recorderBusy = ref.read(radioRecorderProvider) != null;
    for (final e in [...state]) {
      switch (dvrActionFor(
        e,
        now,
        recorderBusy: recorderBusy && _liveId != e.id,
      )) {
        case DvrAction.none:
          break;
        case DvrAction.saveTimefree:
          unawaited(_saveTimefree(e));
        case DvrAction.startLive:
          await _startLive(e);
        case DvrAction.stopLive:
          await _stopLive(e);
        case DvrAction.missed:
          _set(
            e.id,
            (x) => x.copyWith(
              status: DvrStatus.failed,
              message: () =>
                  'Missed: the app was not running at the start time',
            ),
          );
        case DvrAction.expired:
          _set(
            e.id,
            (x) => x.copyWith(
              status: DvrStatus.failed,
              message: () => 'Timefree replay expired (Radiko keeps 7 days)',
            ),
          );
      }
    }
    await _updateKeepAlive();
  }

  /// Keeps the app alive (notification) from 10 min before a live timer.
  Future<void> _updateKeepAlive() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    DvrEntry? next;
    for (final e in state) {
      if (e.timefree || e.status != DvrStatus.scheduled) continue;
      if (e.startsAt - now <= const Duration(minutes: 10).inMilliseconds &&
          e.endsAt > now &&
          (next == null || e.startsAt < next.startsAt)) {
        next = e;
      }
    }
    final bg = ref.read(backgroundWorkProvider);
    if (next == null) {
      await bg.clear('dvr-wait');
    } else {
      final t = next.start;
      await bg.set(
        'dvr-wait',
        title: 'Recording soon: ${next.stationName}',
        text:
            '${next.title} at ${t.hour.toString().padLeft(2, '0')}:'
            '${t.minute.toString().padLeft(2, '0')}',
      );
    }
  }

  PlaybackSource? _liveSource(DvrEntry e) {
    final radikoId = e.radikoStationId;
    final url = radikoId != null
        ? ref.read(radikoApiProvider).livePlaylistUrl(radikoId).toString()
        : e.streamUrl;
    if (url == null) return null;
    return PlaybackSource(
      kind: PlaybackKind.station,
      key: 'dvr:${e.id}',
      uri: url,
      title: e.stationName,
      isLive: true,
      extras: {'stationName': e.stationName},
    );
  }

  Future<void> _startLive(DvrEntry e) async {
    final src = _liveSource(e);
    if (src == null) {
      _set(
        e.id,
        (x) => x.copyWith(
          status: DvrStatus.failed,
          message: () => 'No stream address',
        ),
      );
      return;
    }
    _liveId = e.id;
    _set(
      e.id,
      (x) => x.copyWith(status: DvrStatus.recording, message: () => null),
    );
    await ref
        .read(radioRecorderProvider.notifier)
        .start(src, show: e.title.isEmpty ? null : e.title);
  }

  Future<void> _stopLive(DvrEntry e) async {
    if (_liveId != e.id) {
      _set(
        e.id,
        (x) => x.copyWith(
          status: DvrStatus.failed,
          message: () => 'Recording was interrupted',
        ),
      );
      return;
    }
    _liveId = null;
    final path = await ref.read(radioRecorderProvider.notifier).stop();
    _set(
      e.id,
      (x) => path == null
          ? x.copyWith(
              status: DvrStatus.failed,
              message: () => 'Nothing was recorded',
            )
          : x.copyWith(status: DvrStatus.done, path: path, message: () => null),
    );
  }

  /// Downloads the whole programme from the Radiko timefree replay.
  Future<void> _saveTimefree(DvrEntry e) async {
    final stationId = e.radikoStationId, ft = e.ft, to = e.to;
    if (stationId == null || ft == null || to == null || !_saving.add(e.id)) {
      return;
    }
    _set(
      e.id,
      (x) => x.copyWith(
        status: DvrStatus.saving,
        progress: () => null,
        message: () => null,
      ),
    );
    final bg = ref.read(backgroundWorkProvider);
    final api = ref.read(radikoApiProvider);
    final client = http.Client();
    IOSink? sink;
    String? path;
    int? rowId;
    try {
      var media = api.timefreePlaylistUrl(stationId, ft: ft, to: to);
      final seen = <String>{};
      var idle = 0;
      var done = 0;
      while (true) {
        if (byId(e.id) == null) throw const _Removed();
        final res = await client
            .get(media)
            .timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) {
          throw HttpException('Timefree playlist HTTP ${res.statusCode}');
        }
        final pl = HlsPlaylist.parse(res.body, media);
        if (pl.variants.isNotEmpty) {
          media = pl.variants.first;
          continue;
        }
        if (pl.usesFmp4) {
          throw const HttpException('This replay format can\'t be saved yet');
        }
        final fresh = [
          for (final s in pl.segments)
            if (seen.add('$s')) s,
        ];
        for (final seg in fresh) {
          if (byId(e.id) == null) throw const _Removed();
          final data = await client
              .get(seg)
              .timeout(const Duration(seconds: 30));
          if (data.statusCode != 200) {
            throw HttpException('Segment HTTP ${data.statusCode}');
          }
          final bytes = Uint8List.fromList(data.bodyBytes);
          if (sink == null) {
            final opened = await _openFile(
              e,
              audioExtension(bytes, contentType: data.headers['content-type']),
            );
            path = opened.$1;
            sink = opened.$2;
            rowId = await ref
                .read(recordingRepositoryProvider)
                .startRecording(
                  source: 'radiko',
                  stationName: e.stationName,
                  streamUrl: '',
                  filePath: path,
                );
          }
          sink.add(bytes);
          done++;
          final total = pl.ended ? pl.segments.length : null;
          final frac = total == null ? null : done / total;
          _set(e.id, (x) => x.copyWith(progress: () => frac));
          unawaited(
            bg.set(
              'dvr-save',
              title: 'Saving ${e.title}',
              text:
                  '${e.stationName} · '
                  '${total == null ? '$done parts' : '${(frac! * 100).round()}%'}',
              progress: frac == null ? null : frac * 100,
            ),
          );
        }
        if (pl.ended) break;
        // Replays served like a live stream: stop once nothing new comes.
        idle = fresh.isEmpty ? idle + 1 : 0;
        if (idle >= 4) break;
        await Future<void>.delayed(
          Duration(seconds: (pl.targetDuration / 2).clamp(2, 10).toInt()),
        );
      }
      await sink?.flush();
      await sink?.close();
      sink = null;
      if (path == null) throw const HttpException('The replay had no audio');
      if (rowId != null) {
        await ref.read(recordingRepositoryProvider).stopRecording(rowId);
      }
      _set(
        e.id,
        (x) => x.copyWith(
          status: DvrStatus.done,
          path: path,
          progress: () => null,
          message: () => null,
        ),
      );
      unawaited(ref.read(scanControllerProvider.notifier).scan());
    } on _Removed {
      // Entry deleted while saving: drop the partial file.
      try {
        await sink?.close();
        if (path != null) await File(path).delete();
      } catch (_) {}
    } catch (err) {
      try {
        await sink?.close();
      } catch (_) {}
      final msg = err is RadikoApiException ? err.displayMessage : '$err';
      _set(
        e.id,
        (x) => x.copyWith(
          status: DvrStatus.failed,
          progress: () => null,
          message: () => 'Could not save the replay: $msg',
        ),
      );
    } finally {
      client.close();
      _saving.remove(e.id);
      await bg.clear('dvr-save');
    }
  }

  Future<(String, IOSink)> _openFile(DvrEntry e, String ext) async {
    final storage = ref.read(storageServiceProvider);
    var base = sanitizeFileName(
      '${e.stationName}${e.title.isEmpty ? '' : ' - ${e.title}'}',
    );
    if (base.length > 90) base = base.substring(0, 90).trim();
    final name = '${base}_${recordingTimestamp(e.start)}.$ext';
    for (final dir in [
      (await storage.recordingsDir()).path,
      p.join((await storage.root()).path, 'Recordings'),
    ]) {
      try {
        await Directory(dir).create(recursive: true);
        final path = collisionFreePath(dir, name);
        final file = File(path);
        await file.create();
        return (path, file.openWrite());
      } catch (_) {}
    }
    throw const FileSystemException('Cannot create the recording file');
  }
}

class _Removed implements Exception {
  const _Removed();
}

final dvrProvider = NotifierProvider<DvrNotifier, List<DvrEntry>>(
  DvrNotifier.new,
);
