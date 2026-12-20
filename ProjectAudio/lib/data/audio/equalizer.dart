/// Equalizer and loudness boost for everything the app plays (Android's
/// audio effects through just_audio). Settings are one for everything, or
/// one each for music, radio and podcasts, switched by what is playing.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../../core/services/prefs_service.dart';

/// What a setting applies to.
enum EqTarget {
  music('Music'),
  radio('Radio'),
  podcasts('Podcasts');

  const EqTarget(this.label);
  final String label;

  /// From the player's MediaItem `kind` extra (track / station / episode).
  static EqTarget fromKind(Object? kind) => switch (kind) {
    'station' => EqTarget.radio,
    'episode' => EqTarget.podcasts,
    _ => EqTarget.music,
  };
}

/// A preset as a curve of (frequency Hz, gain dB) points, so it fits
/// whatever bands the phone's equalizer has.
class EqPreset {
  const EqPreset(this.id, this.label, this.points);

  final String id;
  final String label;
  final List<(double, double)> points;

  /// Gain at [hz], interpolated on a log-frequency scale.
  double gainAt(double hz) {
    if (points.isEmpty) return 0;
    if (hz <= points.first.$1) return points.first.$2;
    if (hz >= points.last.$1) return points.last.$2;
    for (var i = 1; i < points.length; i++) {
      final (f1, g1) = points[i];
      if (hz > f1) continue;
      final (f0, g0) = points[i - 1];
      final t = (math.log(hz) - math.log(f0)) / (math.log(f1) - math.log(f0));
      return g0 + (g1 - g0) * t;
    }
    return points.last.$2;
  }

  static const flat = EqPreset('flat', 'Flat', [(60.0, 0.0), (16000.0, 0.0)]);

  /// Max Bass: +12 dB shelf on the sub-bass and kick region (30–100 Hz),
  /// easing off through the low mids so voices don't get boomy. Played
  /// through [planGains], the boost becomes a cut of everything else plus
  /// limiter make-up, so it never pushes samples past full scale.
  static const maxBass = EqPreset('max-bass', 'Max Bass', [
    (30.0, 12.0),
    (60.0, 12.0),
    (100.0, 10.0),
    (150.0, 7.0),
    (250.0, 3.0),
    (400.0, 0.0),
    (1000.0, -1.0),
    (4000.0, 0.0),
    (16000.0, 0.0),
  ]);

  static const all = <EqPreset>[
    flat,
    maxBass,
    EqPreset('bass', 'Bass boost', [
      (60.0, 6.0),
      (150.0, 4.0),
      (400.0, 1.0),
      (1000.0, 0.0),
      (16000.0, 0.0),
    ]),
    EqPreset('less-bass', 'Less bass', [
      (60.0, -6.0),
      (150.0, -4.0),
      (400.0, -1.0),
      (1000.0, 0.0),
      (16000.0, 0.0),
    ]),
    EqPreset('treble', 'Treble boost', [
      (60.0, 0.0),
      (2000.0, 0.0),
      (5000.0, 3.0),
      (10000.0, 5.0),
      (16000.0, 6.0),
    ]),
    EqPreset('voice', 'Voice', [
      (60.0, -4.0),
      (200.0, -2.0),
      (1000.0, 2.0),
      (3000.0, 4.0),
      (8000.0, 2.0),
      (16000.0, 0.0),
    ]),
    EqPreset('rock', 'Rock', [
      (60.0, 5.0),
      (200.0, 3.0),
      (800.0, -1.0),
      (2500.0, 2.0),
      (8000.0, 4.0),
      (16000.0, 4.0),
    ]),
    EqPreset('pop', 'Pop', [
      (60.0, -1.0),
      (250.0, 2.0),
      (1000.0, 4.0),
      (4000.0, 2.0),
      (16000.0, -1.0),
    ]),
    EqPreset('jazz', 'Jazz', [
      (60.0, 3.0),
      (250.0, 2.0),
      (1000.0, -1.0),
      (4000.0, 2.0),
      (16000.0, 3.0),
    ]),
    EqPreset('classical', 'Classical', [
      (60.0, 4.0),
      (250.0, 2.0),
      (1000.0, 0.0),
      (4000.0, 2.0),
      (16000.0, 4.0),
    ]),
    EqPreset('electronic', 'Electronic', [
      (60.0, 5.0),
      (250.0, 3.0),
      (1000.0, 0.0),
      (4000.0, 2.0),
      (10000.0, 4.0),
      (16000.0, 5.0),
    ]),
  ];

  static EqPreset? byId(String id) {
    for (final p in all) {
      if (p.id == id) return p;
    }
    return null;
  }
}

/// One equalizer setting. [preset] is a preset id or `custom`, in which
/// case [gains] holds the dB of each band.
@immutable
class EqSettings {
  const EqSettings({
    this.enabled = false,
    this.preset = 'flat',
    this.gains = const [],
    this.loudness = 0,
    this.preventClipping = true,
  });

  static const custom = 'custom';

  final bool enabled;
  final String preset;
  final List<double> gains;

  /// Loudness boost in dB (0 = off).
  final double loudness;

  /// Gain staging on (default): boosts are turned into cuts of the other
  /// bands plus limiter make-up, see [planGains].
  final bool preventClipping;

  bool get isMaxBass => enabled && preset == EqPreset.maxBass.id;

  /// dB for each band centred at [centresHz].
  List<double> gainsFor(List<double> centresHz) {
    if (preset == custom) {
      return [
        for (var i = 0; i < centresHz.length; i++)
          i < gains.length ? gains[i] : 0,
      ];
    }
    final p = EqPreset.byId(preset) ?? EqPreset.flat;
    return [for (final hz in centresHz) p.gainAt(hz)];
  }

  EqSettings copyWith({
    bool? enabled,
    String? preset,
    List<double>? gains,
    double? loudness,
    bool? preventClipping,
  }) => EqSettings(
    enabled: enabled ?? this.enabled,
    preset: preset ?? this.preset,
    gains: gains ?? this.gains,
    loudness: loudness ?? this.loudness,
    preventClipping: preventClipping ?? this.preventClipping,
  );

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'preset': preset,
    'gains': gains,
    'loudness': loudness,
    'preventClipping': preventClipping,
  };

  static EqSettings fromJson(Object? j) {
    if (j is! Map) return const EqSettings();
    final gains = j['gains'];
    return EqSettings(
      enabled: j['enabled'] == true,
      preset: j['preset'] is String ? j['preset'] as String : 'flat',
      gains: gains is List
          ? [
              for (final g in gains)
                if (g is num) g.toDouble(),
            ]
          : const [],
      loudness: j['loudness'] is num ? (j['loudness'] as num).toDouble() : 0,
      preventClipping: j['preventClipping'] != false,
    );
  }
}

/// What actually goes to the audio effects for one setting.
@immutable
class EqGainPlan {
  const EqGainPlan({
    required this.bandGains,
    required this.preampDb,
    required this.limiterGainDb,
  });

  /// dB per band, clamped to the phone's range.
  final List<double> bandGains;

  /// Attenuation applied to every band (0 or negative).
  final double preampDb;

  /// Target gain for the loudness enhancer (0 = off). Android's
  /// LoudnessEnhancer compresses samples that would go past full scale
  /// instead of clipping them, so it doubles as the limiter here.
  final double limiterGainDb;
}

/// Make-up gain is half the pre-amp cut, at most this much: enough that
/// Max Bass doesn't sound quieter than Flat, little enough that the limiter
/// only touches peaks.
const maxMakeupDb = 6.0;

/// Gain staging for [s] on bands centred at [centresHz].
///
/// An equalizer that boosts a band can push loud passages past 0 dBFS, which
/// is heard as crackle or distortion — worst with bass, where most of the
/// energy is. With [EqSettings.preventClipping] the whole curve is shifted
/// down by its highest boost (the pre-amp), so no band gains anything; the
/// shape, and so the sound, is the same. Half of that cut comes back as
/// limiter make-up, plus the user's own loudness boost.
EqGainPlan planGains(
  EqSettings s,
  List<double> centresHz, {
  required double minDb,
  required double maxDb,
}) {
  final raw = s.gainsFor(centresHz);
  final peak = raw.fold<double>(0, (m, g) => g > m ? g : m);
  final preamp = s.preventClipping ? -peak : 0.0;
  final makeup = s.preventClipping ? math.min(peak / 2, maxMakeupDb) : 0.0;
  return EqGainPlan(
    bandGains: [for (final g in raw) (g + preamp).clamp(minDb, maxDb).toDouble()],
    preampDb: preamp,
    limiterGainDb: math.max(0.0, s.loudness + makeup),
  );
}

/// The phone's bands: centre frequencies and the gain range.
class EqBands {
  const EqBands({
    required this.centresHz,
    required this.minDb,
    required this.maxDb,
  });

  final List<double> centresHz;
  final double minDb;
  final double maxDb;
}

class EqualizerController extends ChangeNotifier {
  EqualizerController({
    required this._prefs,
    AndroidEqualizer? equalizer,
    this._loudness,
  }) : _eq = equalizer {
    _load();
  }

  final PrefsService _prefs;
  final AndroidEqualizer? _eq;
  final AndroidLoudnessEnhancer? _loudness;

  /// False where the platform has no equalizer (iOS, tests).
  bool get available => _eq != null;

  bool _sameForAll = true;
  bool get sameForAll => _sameForAll;

  EqSettings _all = const EqSettings();
  final Map<EqTarget, EqSettings> _byTarget = {};

  /// What is playing now (decides which setting is applied).
  EqTarget get active => _active;
  EqTarget _active = EqTarget.music;

  EqSettings settingsFor(EqTarget target) =>
      _sameForAll ? _all : (_byTarget[target] ?? const EqSettings());

  /// The bands, once the player has loaded something (Android creates the
  /// equalizer with the first audio); null until then or without one.
  Future<EqBands?> bands() async {
    final eq = _eq;
    if (eq == null) return null;
    try {
      final p = await eq.parameters.timeout(const Duration(seconds: 3));
      return EqBands(
        centresHz: [for (final b in p.bands) b.centerFrequency],
        minDb: p.minDecibels,
        maxDb: p.maxDecibels,
      );
    } catch (_) {
      return null;
    }
  }

  /// Switches the applied setting as the player moves between music,
  /// radio and podcasts.
  StreamSubscription<MediaItem?> follow(Stream<MediaItem?> items) =>
      items.listen((item) {
        if (item == null) return;
        final target = EqTarget.fromKind(item.extras?['kind']);
        if (target == _active) return;
        _active = target;
        notifyListeners();
        if (!_sameForAll) _schedule();
      });

  /// [persist] false for in-between values (a slider being dragged).
  Future<void> update(
    EqTarget target,
    EqSettings settings, {
    bool persist = true,
  }) async {
    if (_sameForAll) {
      _all = settings;
    } else {
      _byTarget[target] = settings;
    }
    notifyListeners();
    if (persist) await _save();
    if (_sameForAll || target == _active) _schedule();
  }

  Future<void> setSameForAll(bool same) async {
    if (same == _sameForAll) return;
    if (!same) {
      // Start each kind from the shared setting.
      for (final t in EqTarget.values) {
        _byTarget[t] ??= _all;
      }
    } else {
      _all = settingsFor(_active);
    }
    _sameForAll = same;
    notifyListeners();
    await _save();
    _schedule();
  }

  // ---------------------------------------------------------------- apply

  Future<void> _applying = Future.value();
  bool _applyQueued = false;

  /// Applies in order, at most one waiting (it reads the latest settings,
  /// so a dragged slider doesn't pile up calls). An equalizer that isn't
  /// created yet is applied as soon as the player loads something.
  void _schedule() {
    if (_applyQueued) return;
    _applyQueued = true;
    _applying = _applying.then((_) {
      _applyQueued = false;
      return _apply();
    }).catchError((Object _) {});
  }

  Future<void> _apply() async {
    final eq = _eq;
    if (eq == null) return;
    final s = settingsFor(_active);
    await eq.setEnabled(s.enabled);
    final loud = _loudness;
    if (!s.enabled) {
      await loud?.setEnabled(false);
      return;
    }
    final p = await eq.parameters;
    final plan = planGains(
      s,
      [for (final b in p.bands) b.centerFrequency],
      minDb: p.minDecibels,
      maxDb: p.maxDecibels,
    );
    // Lower gain before raising gain, so the change never passes through a
    // louder state than either end (e.g. bands back at 0 dB while the
    // limiter still adds Max Bass make-up).
    Future<void> bandsNow() async {
      for (var i = 0; i < p.bands.length; i++) {
        await p.bands[i].setGain(plan.bandGains[i]);
      }
    }

    Future<void> limiterNow() async {
      if (loud == null) return;
      await loud.setTargetGain(plan.limiterGainDb);
      await loud.setEnabled(plan.limiterGainDb > 0);
    }

    final limiterDrops =
        loud != null && plan.limiterGainDb < (loud.enabled ? loud.targetGain : 0);
    if (limiterDrops) {
      await limiterNow();
      await bandsNow();
    } else {
      await bandsNow();
      await limiterNow();
    }
  }

  /// The plan for what is playing now (for the screen's headroom readout).
  Future<EqGainPlan?> currentPlan(EqTarget target) async {
    final bands = await this.bands();
    if (bands == null) return null;
    return planGains(
      settingsFor(target),
      bands.centresHz,
      minDb: bands.minDb,
      maxDb: bands.maxDb,
    );
  }

  /// One-tap Max Bass for [target] (Now Playing, the EQ screen). Turning it
  /// off goes back to Flat.
  Future<void> setMaxBass(EqTarget target, bool on) => update(
    target,
    settingsFor(target).copyWith(
      enabled: on ? true : null,
      preset: on ? EqPreset.maxBass.id : EqPreset.flat.id,
      gains: const [],
    ),
  );

  // ---------------------------------------------------------------- storage

  void _load() {
    final raw = _prefs.getString(PrefsService.kEqualizer);
    if (raw != null) {
      try {
        final j = jsonDecode(raw);
        if (j is Map) {
          _sameForAll = j['same'] != false;
          _all = EqSettings.fromJson(j['all']);
          for (final t in EqTarget.values) {
            if (j[t.name] != null) {
              _byTarget[t] = EqSettings.fromJson(j[t.name]);
            }
          }
        }
      } catch (_) {
        /* unreadable: start flat */
      }
    }
    _schedule();
  }

  Future<void> _save() => _prefs.setString(
    PrefsService.kEqualizer,
    jsonEncode({
      'same': _sameForAll,
      'all': _all.toJson(),
      for (final e in _byTarget.entries) e.key.name: e.value.toJson(),
    }),
  );
}
