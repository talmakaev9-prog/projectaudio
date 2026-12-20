/// Keeps the programme that is on air on the Radiko station being played:
/// polls `/now` every 60 s (and right after a programme ends), exposes it
/// to the player UI and refreshes the lock-screen / notification metadata.
library;

import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/remote/radiko_api.dart';
import '../../../main.dart' show audioHandlerProvider, radikoApiProvider;
import '../../player/application/player_providers.dart';

class RadikoOnAir {
  const RadikoOnAir({
    required this.stationId,
    this.programme,
    this.error,
    this.loading = false,
  });

  final String stationId;
  final RadikoProgramme? programme;
  final String? error;
  final bool loading;

  /// 0..1 through the current time slot, or null when times are unknown.
  double? progressAt(DateTime now) {
    final a = programme?.startsAt, b = programme?.endsAt;
    if (a == null || b == null || b <= a) return null;
    return ((now.millisecondsSinceEpoch - a) / (b - a)).clamp(0.0, 1.0);
  }
}

class RadikoOnAirNotifier extends Notifier<RadikoOnAir?> {
  Timer? _timer;
  String? _stationId;

  @override
  RadikoOnAir? build() {
    ref.listen<AsyncValue<MediaItem?>>(mediaItemProvider, (_, next) {
      _follow(next.valueOrNull);
    }, fireImmediately: true);
    ref.onDispose(() => _timer?.cancel());
    return null;
  }

  void _follow(MediaItem? item) {
    final id = (item != null && item.isLiveRadio)
        ? item.extra('radikoStationId')
        : null;
    if (id == _stationId) return;
    _stationId = id;
    _timer?.cancel();
    if (id == null) {
      state = null;
      return;
    }
    state = RadikoOnAir(stationId: id, loading: true);
    unawaited(refresh());
  }

  /// Fetches `/now` for the followed station and schedules the next poll.
  Future<void> refresh() async {
    final id = _stationId;
    if (id == null) return;
    _timer?.cancel();
    var next = const Duration(seconds: 60);
    try {
      final now = await ref.read(radikoApiProvider).now();
      if (_stationId != id) return;
      final prog = now[id];
      final previous = state?.programme;
      state = RadikoOnAir(stationId: id, programme: prog);
      if (prog != null &&
          (previous?.title != prog.title ||
              previous?.startsAt != prog.startsAt)) {
        _pushToMediaSession(prog);
      }
      // Re-check just after the programme ends, if that's sooner.
      final ends = prog?.endsAt;
      if (ends != null) {
        final untilEnd = Duration(
          milliseconds: ends - DateTime.now().millisecondsSinceEpoch + 5000,
        );
        if (untilEnd > Duration.zero && untilEnd < next) next = untilEnd;
      }
    } on RadikoApiException catch (e) {
      if (_stationId != id) return;
      state = RadikoOnAir(
        stationId: id,
        programme: state?.programme,
        error: e.displayMessage,
      );
    } catch (e) {
      if (_stationId != id) return;
      state = RadikoOnAir(
        stationId: id,
        programme: state?.programme,
        error: '$e',
      );
    }
    _timer = Timer(next, () => unawaited(refresh()));
  }

  void _pushToMediaSession(RadikoProgramme prog) {
    final api = ref.read(radikoApiProvider);
    final handler = ref.read(audioHandlerProvider);
    final item = handler.mediaItem.valueOrNull;
    if (item == null || item.extra('radikoStationId') != _stationId) return;
    handler.updateCurrentDisplay(
      artist: [
        prog.title,
        if (prog.performer != null && prog.performer!.isNotEmpty)
          prog.performer!,
      ].join(' · '),
      artworkUri:
          api.artworkUrl(prog.image)?.toString() ?? item.extra('stationLogo'),
    );
  }
}

final radikoOnAirProvider = NotifierProvider<RadikoOnAirNotifier, RadikoOnAir?>(
  RadikoOnAirNotifier.new,
);
