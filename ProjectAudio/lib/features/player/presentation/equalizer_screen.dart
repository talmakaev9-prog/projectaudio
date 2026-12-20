/// Equalizer: on/off, presets, per-band gains and a loudness boost, for
/// everything or separately for music, radio and podcasts.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/app_theme.dart';
import '../../../core/ui/common.dart';
import '../../../data/audio/equalizer.dart';
import '../../../main.dart' show equalizerProvider;

class EqualizerScreen extends ConsumerStatefulWidget {
  const EqualizerScreen({super.key});

  static Route<void> route() =>
      MaterialPageRoute<void>(builder: (_) => const EqualizerScreen());

  @override
  ConsumerState<EqualizerScreen> createState() => _EqualizerScreenState();
}

class _EqualizerScreenState extends ConsumerState<EqualizerScreen> {
  late final EqualizerController _eq = ref.read(equalizerProvider);

  /// Which setting is being edited when they are separate (starts on what
  /// is playing).
  late EqTarget _target = _eq.active;

  late Future<EqBands?> _bands = _eq.bands();

  EqSettings get _settings => _eq.settingsFor(_target);

  /// [persist] false while a slider is dragged (saved on release).
  Future<void> _set(EqSettings s, {bool persist = true}) =>
      _eq.update(_target, s, persist: persist);

  static String _hz(double hz) => hz >= 1000
      ? '${(hz / 1000).toStringAsFixed(hz % 1000 == 0 ? 0 : 1)} kHz'
      : '${hz.round()} Hz';

  static String _db(double db) =>
      '${db > 0 ? '+' : ''}${db.toStringAsFixed(1)} dB';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Equalizer'),
        actions: [
          if (_eq.available)
            TextButton(
              onPressed: () => _set(
                _settings.copyWith(
                  preset: 'flat',
                  gains: const [],
                  loudness: 0,
                ),
              ),
              child: const Text('Reset'),
            ),
        ],
      ),
      body: !_eq.available
          ? const EmptyState(
              icon: Icons.equalizer,
              title: 'No equalizer here',
              message: 'The equalizer works on Android phones.',
            )
          : ListenableBuilder(
              listenable: _eq,
              builder: (context, _) => _body(context),
            ),
    );
  }

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    final s = _settings;
    return ListView(
      padding: const EdgeInsets.only(bottom: 24),
      children: [
        SwitchListTile(
          title: const Text('Same for everything'),
          subtitle: const Text(
            'Turn off for separate settings for music, radio and podcasts',
          ),
          value: _eq.sameForAll,
          onChanged: _eq.setSameForAll,
        ),
        if (!_eq.sameForAll)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: SegmentedButton<EqTarget>(
              segments: [
                for (final t in EqTarget.values)
                  ButtonSegment(
                    value: t,
                    label: Text(t.label),
                    icon: t == _eq.active
                        ? const Icon(Icons.graphic_eq, size: 18)
                        : null,
                  ),
              ],
              selected: {_target},
              onSelectionChanged: (v) => setState(() => _target = v.first),
            ),
          ),
        _MaxBassCard(
          on: s.isMaxBass,
          onChanged: (on) => _eq.setMaxBass(_target, on),
        ),
        const Divider(),
        SwitchListTile(
          title: Text(
            _eq.sameForAll ? 'Equalizer' : 'Equalizer for ${_target.label}',
          ),
          value: s.enabled,
          onChanged: (on) => _set(s.copyWith(enabled: on)),
        ),
        SwitchListTile(
          secondary: const Icon(Icons.shield_outlined),
          title: const Text('Prevent distortion'),
          subtitle: Text(
            s.preventClipping
                ? 'Boosts are made by turning the other bands down, '
                      'with a limiter on top'
                : 'Off: big boosts can crackle on loud songs',
          ),
          value: s.preventClipping,
          onChanged: (on) => _set(s.copyWith(preventClipping: on)),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final p in EqPreset.all)
                ChoiceChip(
                  label: Text(p.label),
                  selected: s.preset == p.id,
                  onSelected: (_) => _set(
                    s.copyWith(enabled: true, preset: p.id, gains: const []),
                  ),
                ),
              if (s.preset == EqSettings.custom)
                const ChoiceChip(
                  label: Text('Custom'),
                  selected: true,
                  onSelected: null,
                ),
            ],
          ),
        ),
        FutureBuilder<EqBands?>(
          future: _bands,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.all(24),
                child: centeredSpinner,
              );
            }
            final bands = snap.data;
            if (bands == null) {
              return ListTile(
                leading: const Icon(Icons.info_outline),
                title: const Text(
                  'Play something to adjust each band. Presets work now.',
                ),
                trailing: TextButton(
                  onPressed: () => setState(() => _bands = _eq.bands()),
                  child: const Text('Try again'),
                ),
              );
            }
            final gains = s.gainsFor(bands.centresHz);
            final plan = planGains(
              s,
              bands.centresHz,
              minDb: bands.minDb,
              maxDb: bands.maxDb,
            );
            return Column(
              children: [
                if (s.enabled && plan.preampDb < 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      'Headroom: pre-amp ${_db(plan.preampDb)}, '
                      'limiter ${_db(plan.limiterGainDb)}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                for (var i = 0; i < bands.centresHz.length; i++)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 64,
                          child: Text(
                            _hz(bands.centresHz[i]),
                            style: theme.textTheme.labelLarge,
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            min: bands.minDb,
                            max: bands.maxDb,
                            value: gains[i]
                                .clamp(bands.minDb, bands.maxDb)
                                .toDouble(),
                            semanticFormatterCallback: _db,
                            onChanged: (v) => _set(
                              s.copyWith(
                                enabled: true,
                                preset: EqSettings.custom,
                                gains: [
                                  for (var j = 0; j < gains.length; j++)
                                    j == i ? v : gains[j],
                                ],
                              ),
                              persist: false,
                            ),
                            onChangeEnd: (_) => _set(_settings),
                          ),
                        ),
                        SizedBox(
                          width: 64,
                          child: Text(
                            _db(gains[i]),
                            textAlign: TextAlign.end,
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
        const Divider(),
        ListTile(
          title: const Text('Loudness boost'),
          subtitle: const Text(
            'Makes quiet podcasts and radio easier to hear',
          ),
          trailing: Text(s.loudness == 0 ? 'Off' : _db(s.loudness)),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Slider(
            max: 10,
            divisions: 10,
            value: s.loudness.clamp(0, 10).toDouble(),
            label: s.loudness == 0 ? 'Off' : _db(s.loudness),
            onChanged: (v) => _set(
              s.copyWith(enabled: true, loudness: v),
              persist: false,
            ),
            onChangeEnd: (_) => _set(_settings),
          ),
        ),
      ],
    );
  }
}

/// One-tap Max Bass: a big switch above the presets.
class _MaxBassCard extends StatelessWidget {
  const _MaxBassCard({required this.on, required this.onChanged});

  final bool on;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Card(
      color: on ? scheme.primaryContainer : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppTheme.radiusM),
        onTap: () => onChanged(!on),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
          child: Row(
            children: [
              Icon(
                Icons.speaker_rounded,
                size: 32,
                color: on ? scheme.onPrimaryContainer : scheme.primary,
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Max Bass',
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: on ? scheme.onPrimaryContainer : null,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '+12 dB below 100 Hz, without clipping',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: on
                            ? scheme.onPrimaryContainer
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(value: on, onChanged: onChanged),
            ],
          ),
        ),
      ),
    );
  }
}
