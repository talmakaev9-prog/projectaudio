/// Radio: Favorites (both sources), Radiko (Japanese stations via the
/// proxy, with now-playing, schedule and timefree replay) and Browse
/// (worldwide stations from Radio Browser).
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/common.dart';
import '../../../data/db/app_database.dart';
import '../../../data/remote/radiko_api.dart';
import '../../../data/remote/radio_browser_client.dart';
import '../../../main.dart' show radikoApiProvider, stationRepositoryProvider;
import '../../player/application/player_providers.dart';
import '../application/radio_providers.dart';
import '../../recording/presentation/recordings_screen.dart';
import 'browse_filters.dart';
import 'custom_station_screen.dart';
import 'radiko_schedule_screen.dart';
import '../../../core/ui/motion.dart';

class RadioTab extends StatelessWidget {
  const RadioTab({super.key});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 3,
      // Opens on Browse (the middle tab).
      initialIndex: 1,
      animationDuration: context.motion.of(kTabScrollDuration),
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Radio'),
          actions: [
            IconButton(
              tooltip: 'Recordings',
              icon: const Icon(Icons.fiber_manual_record_outlined),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const RecordingsScreen()),
              ),
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'My radio'),
              Tab(text: 'Browse'),
              Tab(text: 'Radiko'),
            ],
          ),
        ),
        body: const TabBarView(
          children: [_FavoritesView(), _BrowseView(), _RadikoView()],
        ),
      ),
    );
  }
}

/// Shared runner: plays and reports failures as a snackbar.
Future<void> _run(BuildContext context, Future<void> Function() action) async {
  try {
    await action();
  } on RadikoApiException catch (e) {
    if (context.mounted) showSnack(context, e.displayMessage);
  } catch (e) {
    if (context.mounted) showSnack(context, 'Could not play: $e');
  }
}

bool _isCurrentStation(
  WidgetRef ref,
  String source,
  String? uuid, {
  String? name,
}) {
  final item = ref.watch(mediaItemProvider).valueOrNull;
  if (item == null || !item.isStation) return false;
  final favs = ref.watch(favoriteStationsProvider).valueOrNull;
  // MediaItem ids are `station:<rowid>`: exact match for saved stations,
  // otherwise fall back to the station name.
  final row = favs?.where((s) => 'station:${s.id}' == item.id).firstOrNull;
  if (row != null) return row.source == source && row.stationUuid == uuid;
  return name != null && item.title == name;
}

// ---------------------------------------------------------------- Favorites

class _FavoritesView extends ConsumerWidget {
  const _FavoritesView();

  void _add(BuildContext context) =>
      Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => const CustomStationScreen()));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favs = ref.watch(favoriteStationsProvider).valueOrNull;
    final mine = ref.watch(customStationsProvider).valueOrNull;
    final recent = ref.watch(recentStationsProvider).valueOrNull ?? const [];
    final radiko = ref.watch(radikoApiProvider);
    if (favs == null || mine == null) return centeredSpinner;
    final otherFavs = favs.where((s) => s.source != sourceCustom).toList();
    // Next / Previous in the player follow this on-screen order.
    final ordered = [...mine, ...otherFavs];

    Widget tile(
      Station s, {
      required bool custom,
      List<Station>? playList,
    }) {
      final isRadiko = s.source == sourceRadiko;
      final playing = _isCurrentStation(
        ref,
        s.source,
        s.stationUuid,
        name: custom ? s.name : null,
      );
      return ListTile(
        leading: Artwork(
          source: isRadiko
              ? radiko.artworkUrl(s.favicon)?.toString()
              : s.favicon,
          size: 48,
          icon: custom ? Icons.cell_tower : Icons.radio,
        ),
        title: Text(
          s.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: playing
              ? TextStyle(
                  color: Theme.of(context).colorScheme.primary,
                  fontWeight: FontWeight.w600,
                )
              : null,
        ),
        subtitle: Text(
          custom
              ? [
                  if (s.tags != null && s.tags!.isNotEmpty) s.tags!,
                  Uri.tryParse(s.resolvedUrl ?? s.streamUrl ?? '')?.host ?? '',
                ].where((x) => x.isNotEmpty).join(' · ')
              : isRadiko
              ? 'Radiko · ${s.tags ?? ''}'
              : _stationDetails(s.country, s.codec, s.bitrate),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        onTap: () => _run(
          context,
          () => ref
              .read(radioActionsProvider)
              .playSavedList(playList ?? ordered, s),
        ),
        onLongPress: () => _showStationInfo(context, s),
        trailing: custom
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: s.favorite ? 'Unfavorite' : 'Favorite',
                    icon: Icon(s.favorite ? Icons.star : Icons.star_outline),
                    color: s.favorite ? Colors.amber : null,
                    onPressed: () => ref
                        .read(stationRepositoryProvider)
                        .setFavorite(s.id, !s.favorite),
                  ),
                  IconButton(
                    tooltip: 'Edit',
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => CustomStationScreen(station: s),
                      ),
                    ),
                  ),
                ],
              )
            : s.favorite
            ? IconButton(
                tooltip: 'Remove from favorites',
                icon: const Icon(Icons.star),
                color: Colors.amber,
                onPressed: () => ref.read(radioActionsProvider).unfavorite(s),
              )
            : IconButton(
                tooltip: 'Favorite',
                icon: const Icon(Icons.star_outline),
                onPressed: () => ref
                    .read(stationRepositoryProvider)
                    .setFavorite(s.id, true),
              ),
      );
    }

    if (ordered.isEmpty && recent.isEmpty) {
      return EmptyState(
        icon: Icons.star_outline,
        title: 'Your radio',
        message:
            'Add your own stream, or tap the star on any Radiko or '
            'Browse station to keep it here.',
        actionLabel: 'Add a station',
        onAction: () => _add(context),
      );
    }
    final header = Theme.of(context).textTheme.titleSmall
        ?.copyWith(color: Theme.of(context).colorScheme.primary);
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'add-station',
        onPressed: () => _add(context),
        icon: const Icon(Icons.add),
        label: const Text('Add station'),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 88),
        children: [
          if (mine.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text('My stations', style: header),
            ),
            for (final s in mine) tile(s, custom: true),
          ],
          if (otherFavs.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text('Favorites', style: header),
            ),
            for (final s in otherFavs) tile(s, custom: false),
          ],
          if (recent.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text('Recently played', style: header),
            ),
            for (final s in recent) tile(s, custom: false, playList: recent),
          ],
        ],
      ),
    );
  }
}

String _stationDetails(String? country, String? codec, int? bitrate) => [
  if (country != null && country.isNotEmpty) country,
  if (codec != null && codec.isNotEmpty) codec.toUpperCase(),
  if (bitrate != null && bitrate > 0) '$bitrate kbps',
].join(' · ');

void _showStationInfo(BuildContext context, Station s) {
  showDialog<void>(
    context: context,
    animationStyle: context.motion.dialog,
    builder: (ctx) => AlertDialog(
      title: Text(s.name),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (label, value) in [
            (
              'Source',
              switch (s.source) {
                sourceRadiko => 'Radiko',
                sourceCustom => 'Added by you',
                _ => 'Radio Browser',
              },
            ),
            ('Stream', s.source == sourceCustom ? s.resolvedUrl : null),
            ('Country', s.country),
            ('Codec', s.codec?.toUpperCase()),
            ('Bitrate', s.bitrate == null ? null : '${s.bitrate} kbps'),
            ('Tags', s.tags),
            ('Homepage', s.homepage),
          ])
            if (value != null && value.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: SelectableText('$label: $value'),
              ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}

// ---------------------------------------------------------------- Radiko

class _RadikoView extends ConsumerStatefulWidget {
  const _RadikoView();

  @override
  ConsumerState<_RadikoView> createState() => _RadikoViewState();
}

class _RadikoViewState extends ConsumerState<_RadikoView>
    with AutomaticKeepAliveClientMixin {
  Timer? _poll;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    // Spec: poll /now about every 60 s.
    _poll = Timer.periodic(const Duration(seconds: 60), (_) {
      if (mounted) ref.invalidate(radikoNowProvider);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  void _retry() {
    ref.invalidate(radikoAreaProvider);
    ref.invalidate(radikoStationsProvider);
    ref.invalidate(radikoNowProvider);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final stations = ref.watch(radikoStationsProvider);
    final area = ref.watch(radikoAreaProvider).valueOrNull;
    final now = ref.watch(radikoNowProvider).valueOrNull ?? const {};
    final favKeys = ref.watch(favoriteKeysProvider);
    final api = ref.watch(radikoApiProvider);

    return stations.when(
      loading: () => centeredSpinner,
      error: (e, _) {
        final err = e is RadikoApiException ? e : null;
        return ErrorState(
          message: err?.displayMessage ?? '$e',
          onRetry: (err == null || err.retryable) ? _retry : null,
        );
      },
      data: (list) {
        final serverArea = area?.areaId ?? list.areaId;
        bool isAvailable(RadikoStation s) =>
            s.areaId == null ||
            serverArea.isEmpty ||
            s.areaId == serverArea ||
            (area?.premium ?? false);
        return RefreshIndicator(
          onRefresh: () async {
            _retry();
            await ref.read(radikoStationsProvider.future);
          },
          child: ListView.builder(
            itemCount: list.stations.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) {
                return ListTile(
                  dense: true,
                  leading: const Icon(Icons.location_on_outlined),
                  title: Text(
                    area == null
                        ? 'Radiko · area ${list.areaId}'
                        : 'Radiko · ${area.areaName ?? area.areaId}'
                              '${area.premium ? ' · Premium' : ''}',
                  ),
                  subtitle: const Text(
                    'Live Japanese radio through your proxy. '
                    'Tap the calendar to replay the past week.',
                  ),
                );
              }
              final s = list.stations[i - 1];
              final available = isAvailable(s);
              final prog = now[s.id];
              final fav = favKeys.contains('$sourceRadiko:${s.id}');
              final playing = _isCurrentStation(
                ref,
                sourceRadiko,
                s.id,
                name: s.name,
              );

              return Opacity(
                opacity: available ? 1 : 0.45,
                child: ListTile(
                  leading: Artwork(
                    source: api.artworkUrl(s.logo)?.toString(),
                    size: 52,
                    icon: Icons.radio,
                  ),
                  title: Text(
                    s.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: playing
                        ? TextStyle(
                            color: Theme.of(context).colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          )
                        : null,
                  ),
                  subtitle: prog == null
                      ? Text(s.asciiName ?? s.id)
                      : Text(
                          [
                            prog.title,
                            if (prog.performer != null &&
                                prog.performer!.isNotEmpty)
                              prog.performer!,
                            if (_timeRange(prog) != null) _timeRange(prog)!,
                          ].join(' · '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                  onTap: () {
                    if (!available) {
                      showSnack(
                        context,
                        'Outside server\'s area (needs Radiko Premium)',
                      );
                      return;
                    }
                    _run(
                      context,
                      () => ref
                          .read(radioActionsProvider)
                          .playRadikoList(
                            list.stations,
                            s,
                            now: now,
                            playable: isAvailable,
                          ),
                    );
                  },
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Schedule',
                        icon: const Icon(Icons.calendar_month_outlined),
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => RadikoScheduleScreen(
                              station: s,
                              available: available,
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: fav
                            ? 'Remove from favorites'
                            : 'Add to favorites',
                        icon: Icon(fav ? Icons.star : Icons.star_outline),
                        color: fav ? Colors.amber : null,
                        onPressed: () => ref
                            .read(radioActionsProvider)
                            .toggleRadikoFavorite(s),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

String? _timeRange(RadikoProgramme p) {
  final a = p.startsAt, b = p.endsAt;
  if (a == null || b == null) return null;
  String hm(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  return '${hm(a)}–${hm(b)}';
}

// ---------------------------------------------------------------- Browse

const _genres = [
  'pop',
  'rock',
  'jazz',
  'classical',
  'news',
  'talk',
  'electronic',
  'hiphop',
  'chillout',
  'anime',
  'jpop',
  'country',
  'oldies',
  'lofi',
];

class _BrowseView extends ConsumerStatefulWidget {
  const _BrowseView();

  @override
  ConsumerState<_BrowseView> createState() => _BrowseViewState();
}

class _BrowseViewState extends ConsumerState<_BrowseView>
    with AutomaticKeepAliveClientMixin {
  final _search = TextEditingController();

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _submit(String text) {
    final q = ref.read(browseQueryProvider);
    ref.read(browseQueryProvider.notifier).state = q.copyWith(
      text: text.trim(),
    );
  }

  void _set(BrowseQuery q) => ref.read(browseQueryProvider.notifier).state = q;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final query = ref.watch(browseQueryProvider);
    final results = ref.watch(browseResultsProvider);
    final favKeys = ref.watch(favoriteKeysProvider);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: SearchBar(
            controller: _search,
            hintText: 'Search stations worldwide',
            leading: const Icon(Icons.search),
            onSubmitted: _submit,
            trailing: [
              if (query.text.isNotEmpty)
                IconButton(
                  tooltip: 'Clear search',
                  icon: const Icon(Icons.clear),
                  onPressed: () {
                    _search.clear();
                    _set(query.copyWith(text: ''));
                  },
                ),
              IconButton(
                tooltip: 'Filters',
                icon: Badge(
                  isLabelVisible: query.filterCount > 0,
                  label: Text('${query.filterCount}'),
                  child: const Icon(Icons.tune),
                ),
                onPressed: () => showBrowseFilters(context, ref),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 48,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              // Active filters first, removable.
              for (final (label, clear) in <(String, BrowseQuery)>[
                if (query.countryName.isNotEmpty)
                  (
                    query.countryName,
                    query.copyWith(countryCode: '', countryName: ''),
                  ),
                if (query.language.isNotEmpty)
                  (query.language, query.copyWith(language: '')),
                if (query.codec.isNotEmpty)
                  (query.codec, query.copyWith(codec: '')),
                if (query.bitrateMin > 0)
                  ('${query.bitrateMin}+ kbps', query.copyWith(bitrateMin: 0)),
                if (query.sort != BrowseSort.popular)
                  (query.sort.label, query.copyWith(sort: BrowseSort.popular)),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InputChip(
                    label: Text(label),
                    selected: true,
                    onDeleted: () => _set(clear),
                    onPressed: () => showBrowseFilters(context, ref),
                  ),
                ),
              for (final g in {if (query.tag.isNotEmpty) query.tag, ..._genres})
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: FilterChip(
                    label: Text(g),
                    selected: query.tag == g,
                    onSelected: (on) => _set(query.copyWith(tag: on ? g : '')),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: results.when(
            loading: () => centeredSpinner,
            error: (e, _) => ErrorState(
              message: e is RadioBrowserException
                  ? 'Radio Browser is unreachable. Check your connection.'
                  : '$e',
              onRetry: () => ref.invalidate(browseResultsProvider),
            ),
            data: (list) {
              if (list.isEmpty) {
                return EmptyState(
                  icon: Icons.search_off,
                  title: 'No stations found',
                  message: query.hasFilters
                      ? 'Try removing a filter.'
                      : 'Try another name.',
                  actionLabel: query.isEmpty ? null : 'Clear filters',
                  onAction: () {
                    _search.clear();
                    _set(const BrowseQuery());
                  },
                );
              }
              return ListView.builder(
                itemCount: list.length + 1,
                itemBuilder: (context, i) {
                  if (i == 0) {
                    return ListTile(
                      dense: true,
                      title: Text(
                        [
                          if (query.text.isNotEmpty) '"${query.text}"',
                          if (query.tag.isNotEmpty) query.tag,
                          if (query.countryName.isNotEmpty) query.countryName,
                          if (query.language.isNotEmpty) query.language,
                          query.sort.label,
                        ].join(' · '),
                      ),
                      trailing: query.isEmpty
                          ? null
                          : TextButton(
                              onPressed: () {
                                _search.clear();
                                _set(const BrowseQuery());
                              },
                              child: const Text('Clear all'),
                            ),
                    );
                  }
                  final s = list[i - 1];
                  final fav = favKeys.contains(
                    '$sourceRadioBrowser:${s.stationUuid}',
                  );
                  final details = _stationDetails(
                    s.country,
                    s.codec,
                    s.bitrate,
                  );
                  final tags = (s.tags ?? '')
                      .split(',')
                      .where((t) => t.trim().isNotEmpty)
                      .take(3)
                      .join(', ');
                  return ListTile(
                    leading: Artwork(
                      source: s.favicon,
                      size: 48,
                      icon: Icons.radio,
                    ),
                    title: Text(
                      s.name.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      tags.isEmpty ? details : '$details\n$tags',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    isThreeLine: tags.isNotEmpty,
                    onTap: () => _run(
                      context,
                      () => ref
                          .read(radioActionsProvider)
                          .playRadioBrowserList(list, s),
                    ),
                    trailing: IconButton(
                      tooltip: fav
                          ? 'Remove from favorites'
                          : 'Add to favorites',
                      icon: Icon(fav ? Icons.star : Icons.star_outline),
                      color: fav ? Colors.amber : null,
                      onPressed: () => ref
                          .read(radioActionsProvider)
                          .toggleRadioBrowserFavorite(s),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}
