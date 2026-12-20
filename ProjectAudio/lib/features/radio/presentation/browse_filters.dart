/// Browse filters: country, language, genre, codec, minimum bitrate and
/// sort order, plus a searchable picker for the long lists.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/common.dart';
import '../../../data/remote/radio_browser_client.dart';
import '../application/radio_providers.dart';
import '../../../core/ui/motion.dart';

const _codecs = ['MP3', 'AAC', 'AAC+', 'OGG', 'FLAC', 'OPUS'];
const _bitrates = [64, 96, 128, 192, 256, 320];

/// Opens the filter sheet; applies the result to [browseQueryProvider].
Future<void> showBrowseFilters(BuildContext context, WidgetRef ref) async {
  final current = ref.read(browseQueryProvider);
  final result = await showModalBottomSheet<BrowseQuery>(
    context: context,
    sheetAnimationStyle: context.motion.sheet,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.88,
      child: _FilterSheet(initial: current),
    ),
  );
  if (result != null) ref.read(browseQueryProvider.notifier).state = result;
}

class _FilterSheet extends ConsumerStatefulWidget {
  const _FilterSheet({required this.initial});
  final BrowseQuery initial;

  @override
  ConsumerState<_FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends ConsumerState<_FilterSheet> {
  late BrowseQuery _q = widget.initial;

  Future<RadioBrowserFacet?> _pick(String kind, String title) =>
      showModalBottomSheet<RadioBrowserFacet>(
        context: context,
        sheetAnimationStyle: context.motion.sheet,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => FractionallySizedBox(
          heightFactor: 0.85,
          child: _FacetPicker(kind: kind, title: title),
        ),
      );

  Widget _section(String title, Widget child) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        child,
      ],
    ),
  );

  Widget _pickerTile({
    required IconData icon,
    required String empty,
    required String value,
    required VoidCallback onPick,
    required VoidCallback onClear,
  }) => Card(
    margin: EdgeInsets.zero,
    child: ListTile(
      leading: Icon(icon),
      title: Text(value.isEmpty ? empty : value),
      trailing: value.isEmpty
          ? const Icon(Icons.chevron_right)
          : IconButton(
              tooltip: 'Clear',
              icon: const Icon(Icons.close),
              onPressed: onClear,
            ),
      onTap: onPick,
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
          child: Row(
            children: [
              Text(
                'Filter stations',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const Spacer(),
              TextButton(
                onPressed: () =>
                    setState(() => _q = BrowseQuery(text: _q.text)),
                child: const Text('Reset'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            children: [
              _section(
                'Country',
                _pickerTile(
                  icon: Icons.public,
                  empty: 'Any country',
                  value: _q.countryName,
                  onPick: () async {
                    final f = await _pick('countries', 'Country');
                    if (f != null) {
                      setState(
                        () => _q = _q.copyWith(
                          countryCode: f.code ?? '',
                          countryName: f.name,
                        ),
                      );
                    }
                  },
                  onClear: () => setState(
                    () => _q = _q.copyWith(countryCode: '', countryName: ''),
                  ),
                ),
              ),
              _section(
                'Language',
                _pickerTile(
                  icon: Icons.translate,
                  empty: 'Any language',
                  value: _q.language,
                  onPick: () async {
                    final f = await _pick('languages', 'Language');
                    if (f != null) {
                      setState(() => _q = _q.copyWith(language: f.name));
                    }
                  },
                  onClear: () => setState(() => _q = _q.copyWith(language: '')),
                ),
              ),
              _section(
                'Genre',
                _pickerTile(
                  icon: Icons.style_outlined,
                  empty: 'Any genre',
                  value: _q.tag,
                  onPick: () async {
                    final f = await _pick('tags', 'Genre');
                    if (f != null)
                      setState(() => _q = _q.copyWith(tag: f.name));
                  },
                  onClear: () => setState(() => _q = _q.copyWith(tag: '')),
                ),
              ),
              _section(
                'Format',
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('Any'),
                      selected: _q.codec.isEmpty,
                      onSelected: (_) =>
                          setState(() => _q = _q.copyWith(codec: '')),
                    ),
                    for (final c in _codecs)
                      ChoiceChip(
                        label: Text(c),
                        selected: _q.codec == c,
                        onSelected: (_) =>
                            setState(() => _q = _q.copyWith(codec: c)),
                      ),
                  ],
                ),
              ),
              _section(
                'Minimum quality',
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('Any'),
                      selected: _q.bitrateMin == 0,
                      onSelected: (_) =>
                          setState(() => _q = _q.copyWith(bitrateMin: 0)),
                    ),
                    for (final b in _bitrates)
                      ChoiceChip(
                        label: Text('$b+ kbps'),
                        selected: _q.bitrateMin == b,
                        onSelected: (_) =>
                            setState(() => _q = _q.copyWith(bitrateMin: b)),
                      ),
                  ],
                ),
              ),
              _section(
                'Sort by',
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final s in BrowseSort.values)
                      ChoiceChip(
                        label: Text(s.label),
                        selected: _q.sort == s,
                        onSelected: (_) =>
                            setState(() => _q = _q.copyWith(sort: s)),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => Navigator.pop(context, _q),
                icon: const Icon(Icons.check),
                label: const Text('Show stations'),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Searchable list of countries / languages / genres with station counts.
class _FacetPicker extends ConsumerStatefulWidget {
  const _FacetPicker({required this.kind, required this.title});
  final String kind;
  final String title;

  @override
  ConsumerState<_FacetPicker> createState() => _FacetPickerState();
}

class _FacetPickerState extends ConsumerState<_FacetPicker> {
  String _filter = '';

  @override
  Widget build(BuildContext context) {
    final facets = ref.watch(browseFacetsProvider(widget.kind));
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            autofocus: true,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: 'Search ${widget.title.toLowerCase()}',
              border: const OutlineInputBorder(),
            ),
            onChanged: (v) => setState(() => _filter = v.trim().toLowerCase()),
          ),
        ),
        Expanded(
          child: facets.when(
            loading: () => centeredSpinner,
            error: (e, _) => ErrorState(
              message: 'Could not load the list. Check your connection.',
              onRetry: () => ref.invalidate(browseFacetsProvider(widget.kind)),
            ),
            data: (all) {
              final list = _filter.isEmpty
                  ? all
                  : all
                        .where((f) => f.name.toLowerCase().contains(_filter))
                        .toList();
              if (list.isEmpty) {
                return const EmptyState(
                  icon: Icons.search_off,
                  title: 'No matches',
                );
              }
              return ListView.builder(
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final f = list[i];
                  return ListTile(
                    title: Text(_titleCase(f.name)),
                    trailing: Text('${f.stationCount}'),
                    onTap: () => Navigator.pop(context, f),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  /// Radio Browser lists languages and tags in lower case.
  static String _titleCase(String s) => s.isEmpty
      ? s
      : s
            .split(' ')
            .map((w) => w.isEmpty ? w : w[0].toUpperCase() + w.substring(1))
            .join(' ');
}
