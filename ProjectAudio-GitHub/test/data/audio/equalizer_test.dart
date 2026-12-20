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

  test('targets follow the playing kind', () {
    expect(EqTarget.fromKind('track'), EqTarget.music);
    expect(EqTarget.fromKind('station'), EqTarget.radio);
    expect(EqTarget.fromKind('episode'), EqTarget.podcasts);
    expect(EqTarget.fromKind(null), EqTarget.music);
  });
}
