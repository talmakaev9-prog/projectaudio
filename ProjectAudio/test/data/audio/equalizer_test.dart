import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/data/audio/equalizer.dart';

void main() {
  group('EqPreset', () {
    const bass = EqPreset('b', 'B', [(100.0, 6.0), (1000.0, 0.0)]);

    test('holds the end values outside its points', () {
      expect(bass.gainAt(30), 6);
      expect(bass.gainAt(20000), 0);
    });

    test('interpolates on a log scale', () {
      // 316 Hz is halfway between 100 and 1000 on a log scale.
      expect(bass.gainAt(316.2278), closeTo(3, 0.001));
    });

    test('every preset id is unique and findable', () {
      final ids = EqPreset.all.map((p) => p.id).toList();
      expect(ids.toSet().length, ids.length);
      for (final id in ids) {
        expect(EqPreset.byId(id)?.id, id);
      }
    });
  });

  group('EqSettings', () {
    const bands = [60.0, 230.0, 910.0, 3600.0, 14000.0];

    test('flat is zero on every band', () {
      expect(const EqSettings().gainsFor(bands), everyElement(0));
    });

    test('custom gains map to bands, missing ones are 0', () {
      const s = EqSettings(preset: EqSettings.custom, gains: [3, -2]);
      expect(s.gainsFor(bands), [3, -2, 0, 0, 0]);
    });

    test('an unknown preset falls back to flat', () {
      expect(const EqSettings(preset: 'gone').gainsFor(bands), everyElement(0));
    });

    test('json round trip', () {
      const s = EqSettings(
        enabled: true,
        preset: EqSettings.custom,
        gains: [1.5, -3],
        loudness: 4,
      );
      final back = EqSettings.fromJson(s.toJson());
      expect(back.enabled, isTrue);
      expect(back.preset, EqSettings.custom);
      expect(back.gains, [1.5, -3]);
      expect(back.loudness, 4);
    });

    test('garbage reads as the default', () {
      final s = EqSettings.fromJson('nope');
      expect(s.enabled, isFalse);
      expect(s.preset, 'flat');
    });
  });

  group('planGains (Max Bass, clipping protection)', () {
    const bands = [60.0, 230.0, 910.0, 3600.0, 14000.0];

    EqGainPlan plan(EqSettings s) =>
        planGains(s, bands, minDb: -15, maxDb: 15);

    test('Max Bass boosts the lows most', () {
      final raw = const EqSettings(
        enabled: true,
        preset: 'max-bass',
        preventClipping: false,
      ).gainsFor(bands);
      expect(raw.first, 12);
      expect(raw.first, greaterThan(raw[1]));
      expect(raw[1], greaterThan(raw[2]));
    });

    test('with protection no band is above 0 dB and the shape is kept', () {
      const s = EqSettings(enabled: true, preset: 'max-bass');
      final p = plan(s);
      final raw = s.gainsFor(bands);
      expect(p.bandGains, everyElement(lessThanOrEqualTo(0)));
      expect(p.preampDb, -12);
      for (var i = 0; i < bands.length; i++) {
        // Same differences between bands as the raw curve.
        expect(p.bandGains[i] - p.bandGains[0], closeTo(raw[i] - raw[0], 1e-9));
      }
    });

    test('make-up gain is half the cut, capped, plus the user boost', () {
      final p = plan(
        const EqSettings(enabled: true, preset: 'max-bass', loudness: 2),
      );
      expect(p.limiterGainDb, maxMakeupDb + 2);
    });

    test('a curve that only cuts needs no pre-amp', () {
      final p = plan(const EqSettings(enabled: true, preset: 'less-bass'));
      expect(p.preampDb, 0);
      expect(p.limiterGainDb, 0);
    });

    test('without protection gains pass through, clamped to the range', () {
      final p = plan(
        const EqSettings(
          enabled: true,
          preset: EqSettings.custom,
          gains: [20, 0, 0, 0, 0],
          preventClipping: false,
        ),
      );
      expect(p.bandGains.first, 15);
      expect(p.preampDb, 0);
    });

    test('protection setting survives a json round trip', () {
      const s = EqSettings(preventClipping: false);
      expect(EqSettings.fromJson(s.toJson()).preventClipping, isFalse);
      expect(EqSettings.fromJson(<String, Object?>{}).preventClipping, isTrue);
    });
  });

  test('targets follow the playing kind', () {
    expect(EqTarget.fromKind('track'), EqTarget.music);
    expect(EqTarget.fromKind('station'), EqTarget.radio);
    expect(EqTarget.fromKind('episode'), EqTarget.podcasts);
    expect(EqTarget.fromKind(null), EqTarget.music);
  });
}
