/// Radio state (Radiko proxy + Radio Browser + unified favorites) and the
/// actions that turn a station into something playing.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../../core/net/discovery_http.dart';
import '../../../data/audio/playback_source.dart';
import '../../../data/db/app_database.dart';
import '../../../data/remote/radiko_api.dart';
import '../../../data/remote/radio_browser_client.dart';
import '../../../main.dart'
    show
        audioHandlerProvider,
        prefsProvider,
        radikoApiProvider,
        stationRepositoryProvider;

const sourceRadiko = 'radiko';
const sourceRadioBrowser = 'radio_browser';

final radioBrowserClientProvider = Provider<RadioBrowserClient>((ref) {
  final c = RadioBrowserClient(
    prefs: ref.watch(prefsProvider),
    priority: ref.watch(networkPriorityProvider),
  );
  ref.onDispose(c.close);
  return c;
});

// ---------------------------------------------------------------- favorites

final favoriteStationsProvider = StreamProvider<List<Station>>(
  (ref) => ref.watch(stationRepositoryProvider).watchFavorites(),
);

/// `source:stationUuid` of every favorite, for star icons in result lists.
final favoriteKeysProvider = Provider<Set<String>>((ref) {
  final favs = ref.watch(favoriteStationsProvider).valueOrNull ?? const [];
  return {for (final s in favs) '${s.source}:${s.stationUuid}'};
});

// ---------------------------------------------------------------- Radiko

final radikoAreaProvider = FutureProvider<RadikoAreaInfo>(
  (ref) => ref.watch(radikoApiProvider).area(),
);

final radikoStationsProvider = FutureProvider<RadikoStationList>(
  (ref) => ref.watch(radikoApiProvider).stations(),
);

/// stationId → current programme. The Radiko view refreshes it every 60 s.
final radikoNowProvider = FutureProvider<Map<String, RadikoProgramme>>(
  (ref) => ref.watch(radikoApiProvider).now(),
);

final radikoScheduleProvider =
    FutureProvider.family<List<RadikoProgramme>, String>(
      (ref, stationId) => ref.watch(radikoApiProvider).schedule(stationId),
    );

// ---------------------------------------------------------------- Radio Browser

/// Sort orders offered in the Browse filters (Radio Browser `order`).
enum BrowseSort {
  popular('clickcount', 'Most listened'),
  votes('votes', 'Most voted'),
  trending('clicktrend', 'Trending now'),
  bitrate('bitrate', 'Highest quality'),
  name('name', 'Name (A–Z)'),
  recent('changetimestamp', 'Recently updated'),
  random('random', 'Random');

  const BrowseSort(this.apiOrder, this.label);
  final String apiOrder;
  final String label;
}

/// What the Browse tab shows: search text plus optional filters.
class BrowseQuery {
  const BrowseQuery({
    this.text = '',
    this.tag = '',
    this.countryCode = '',
    this.countryName = '',
    this.language = '',
    this.codec = '',
    this.bitrateMin = 0,
    this.sort = BrowseSort.popular,
  });

  final String text;
  final String tag;
  final String countryCode;
  final String countryName;
  final String language;
  final String codec;
  final int bitrateMin;
  final BrowseSort sort;

  bool get hasFilters =>
      tag.isNotEmpty ||
      countryCode.isNotEmpty ||
      language.isNotEmpty ||
      codec.isNotEmpty ||
      bitrateMin > 0 ||
      sort != BrowseSort.popular;

  bool get isEmpty => text.isEmpty && !hasFilters;

  int get filterCount => [
    tag.isNotEmpty,
    countryCode.isNotEmpty,
    language.isNotEmpty,
    codec.isNotEmpty,
    bitrateMin > 0,
    sort != BrowseSort.popular,
  ].where((b) => b).length;

  BrowseQuery copyWith({
    String? text,
    String? tag,
    String? countryCode,
    String? countryName,
    String? language,
    String? codec,
    int? bitrateMin,
    BrowseSort? sort,
  }) => BrowseQuery(
    text: text ?? this.text,
    tag: tag ?? this.tag,
    countryCode: countryCode ?? this.countryCode,
    countryName: countryName ?? this.countryName,
    language: language ?? this.language,
    codec: codec ?? this.codec,
    bitrateMin: bitrateMin ?? this.bitrateMin,
    sort: sort ?? this.sort,
  );

  RadioBrowserQuery toApi() => RadioBrowserQuery(
    name: text.isEmpty ? null : text,
    tag: tag.isEmpty ? null : tag,
    countryCode: countryCode.isEmpty ? null : countryCode,
    language: language.isEmpty ? null : language,
    codec: codec.isEmpty ? null : codec,
    bitrateMin: bitrateMin > 0 ? bitrateMin : null,
    order: sort.apiOrder,
    reverse: sort != BrowseSort.name,
    limit: 100,
  );
}

final browseQueryProvider = StateProvider<BrowseQuery>(
  (ref) => const BrowseQuery(),
);

final browseResultsProvider = FutureProvider<List<RadioBrowserStation>>((ref) {
  final q = ref.watch(browseQueryProvider);
  return ref.watch(radioBrowserClientProvider).search(q.toApi());
});

/// Countries / languages / tags lists for the filter pickers (cached for
/// the session once loaded).
final browseFacetsProvider =
    FutureProvider.family<List<RadioBrowserFacet>, String>((ref, kind) {
      return ref.watch(radioBrowserClientProvider).facets(kind);
    });

// ---------------------------------------------------------------- my stations

const sourceCustom = 'custom';

final customStationsProvider = StreamProvider<List<Station>>(
  (ref) => ref.watch(stationRepositoryProvider).watchAll(source: sourceCustom),
);

final recentStationsProvider = StreamProvider<List<Station>>(
  (ref) => ref.watch(stationRepositoryProvider).watchRecentlyPlayed(),
);

class StreamUrlException implements Exception {
  const StreamUrlException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Checks a user-entered stream URL. `.pls` / `.m3u` playlists are opened
/// and the first stream inside is used. Only https streams can play.
Future<String> resolveStreamUrl(String input, {http.Client? client}) async {
  final uri = Uri.tryParse(input.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    throw const StreamUrlException('That is not a valid web address');
  }
  if (uri.isScheme('http')) {
    throw const StreamUrlException(
      'This app only plays secure (https://) streams. Many stations offer '
      'one — try the same address with https://',
    );
  }
  if (!uri.isScheme('https')) {
    throw const StreamUrlException('Stream addresses start with https://');
  }
  final path = uri.path.toLowerCase();
  if (!path.endsWith('.pls') && !path.endsWith('.m3u')) return uri.toString();

  final c = client ?? http.Client();
  try {
    final res = await c.get(uri).timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) {
      throw StreamUrlException('The playlist returned HTTP ${res.statusCode}');
    }
    final body = utf8.decode(res.bodyBytes, allowMalformed: true);
    final urls = <String>[
      for (final line in body.split(RegExp(r'\r?\n')))
        if (RegExp(r'^File\d+=', caseSensitive: false).hasMatch(line.trim()))
          line.trim().substring(line.trim().indexOf('=') + 1).trim()
        else if (line.trim().startsWith('http'))
          line.trim(),
    ];
    final secure = urls.where((u) => u.startsWith('https://')).toList();
    if (secure.isNotEmpty) return secure.first;
    if (urls.isNotEmpty) {
      throw const StreamUrlException(
        'The playlist only lists http:// streams, which this app can\'t play',
      );
    }
    throw const StreamUrlException('No stream address found in the playlist');
  } on StreamUrlException {
    rethrow;
  } on TimeoutException {
    throw const StreamUrlException('The playlist took too long to load');
  } catch (e) {
    throw StreamUrlException('Could not open the playlist: $e');
  } finally {
    if (client == null) c.close();
  }
}

// ---------------------------------------------------------------- actions

class RadioActions {
  RadioActions(this._ref);
  final Ref _ref;

  RadikoApi get _radiko => _ref.read(radikoApiProvider);

  Future<int> _saveRadiko(RadikoStation s) => _ref
      .read(stationRepositoryProvider)
      .upsertStation(
        source: sourceRadiko,
        stationUuid: s.id,
        name: s.name,
        favicon: s.logo,
        homepage: s.href,
        country: 'Japan',
        tags: s.areaId,
      );

  Future<int> _saveRadioBrowser(RadioBrowserStation s) => _ref
      .read(stationRepositoryProvider)
      .upsertStation(
        source: sourceRadioBrowser,
        stationUuid: s.stationUuid,
        name: s.name,
        streamUrl: s.urlResolved,
        resolvedUrl: s.urlResolved,
        homepage: s.homepage,
        favicon: s.favicon,
        codec: s.codec,
        bitrate: s.bitrate,
        language: s.language,
        country: s.country,
        tags: s.tags,
        voteCount: s.votes,
        clickCount: s.clickCount,
      );

  Future<void> _playOnly(PlaybackSource src) =>
      _ref.read(audioHandlerProvider).setQueue([src]);

  /// Plays [sources][index] with the whole list queued, so Next / Previous
  /// step through the list the user picked from (live queues wrap).
  Future<void> _playList(List<PlaybackSource> sources, int index) async {
    if (sources.isEmpty) return;
    await _ref
        .read(audioHandlerProvider)
        .setQueue(sources, index: index < 0 ? 0 : index);
  }

  PlaybackSource _radikoSource(
    RadikoStation s,
    int id, {
    RadikoProgramme? now,
  }) => PlaybackSource(
    kind: PlaybackKind.station,
    key: 'station:$id',
    uri: _radiko.livePlaylistUrl(s.id).toString(),
    title: s.name,
    artist: now?.title,
    artworkUri: _radiko.artworkUrl(now?.image ?? s.logo)?.toString(),
    stationId: id,
    isLive: true,
    extras: {
      'source': sourceRadiko,
      'stationName': s.name,
      'radikoStationId': s.id,
      'stationLogo': _radiko.artworkUrl(s.logo)?.toString(),
      'stationBanner': _radiko.artworkUrl(s.banner)?.toString(),
      'area': s.areaId,
      'format': 'HLS · AAC',
    },
  );

  /// Live Radiko: a fresh `?k=` playlist URL on every play.
  Future<void> playRadiko(RadikoStation s, {RadikoProgramme? now}) async {
    final id = await _saveRadiko(s);
    await _playOnly(_radikoSource(s, id, now: now));
  }

  /// Plays [tapped] with every playable station of [list] queued.
  /// [playable] drops stations outside the server's area; [tapped] is
  /// always kept.
  Future<void> playRadikoList(
    List<RadikoStation> list,
    RadikoStation tapped, {
    Map<String, RadikoProgramme> now = const {},
    bool Function(RadikoStation)? playable,
  }) async {
    final stations = [
      for (final s in list)
        if (s.id == tapped.id || (playable?.call(s) ?? true)) s,
    ];
    final ids = await _ref
        .read(stationRepositoryProvider)
        .transaction(
          () async => [for (final s in stations) await _saveRadiko(s)],
        );
    await _playList([
      for (var i = 0; i < stations.length; i++)
        _radikoSource(stations[i], ids[i], now: now[stations[i].id]),
    ], stations.indexWhere((s) => s.id == tapped.id));
  }

  /// A past programme from the schedule (timefree replay, seekable).
  Future<void> playTimefree(RadikoStation s, RadikoProgramme prog) async {
    final ft = prog.ft, to = prog.to;
    if (ft == null || to == null) return;
    await _playOnly(
      PlaybackSource(
        kind: PlaybackKind.station,
        key: 'timefree:${s.id}:$ft',
        uri: _radiko.timefreePlaylistUrl(s.id, ft: ft, to: to).toString(),
        title: prog.title,
        artist: s.name,
        artworkUri: _radiko.artworkUrl(prog.image ?? s.logo)?.toString(),
        extras: {
          'source': sourceRadiko,
          'stationName': s.name,
          'radikoStationId': s.id,
          'timefree': true,
          'performer': prog.performer,
          'description': prog.description,
          'startsAt': prog.startsAt,
          'endsAt': prog.endsAt,
        },
      ),
    );
  }

  PlaybackSource _radioBrowserSource(
    RadioBrowserStation s,
    String url,
    int id,
  ) => PlaybackSource(
    kind: PlaybackKind.station,
    key: 'station:$id',
    uri: url,
    title: s.name,
    artist: s.country,
    artworkUri: s.favicon,
    stationId: id,
    isLive: true,
    extras: {
      'source': sourceRadioBrowser,
      'stationName': s.name,
      'codec': s.codec,
      'bitrate': s.bitrate,
      'country': s.country,
      'homepage': s.homepage,
    },
  );

  Future<void> playRadioBrowser(RadioBrowserStation s) =>
      playRadioBrowserList([s], s);

  /// Plays [tapped] with the rest of the (filtered) Browse results queued.
  /// Stations without a usable stream are left out.
  Future<void> playRadioBrowserList(
    List<RadioBrowserStation> list,
    RadioBrowserStation tapped,
  ) async {
    if (tapped.bestUrl == null) {
      throw const RadioBrowserException('Station has no stream');
    }
    final stations = [
      for (final s in list)
        if (s.bestUrl != null) s,
    ];
    final ids = await _ref
        .read(stationRepositoryProvider)
        .transaction(
          () async => [for (final s in stations) await _saveRadioBrowser(s)],
        );
    await _playList([
      for (var i = 0; i < stations.length; i++)
        _radioBrowserSource(stations[i], stations[i].bestUrl!, ids[i]),
    ], stations.indexWhere((s) => s.stationUuid == tapped.stationUuid));
  }

  /// A saved station (favorite or one of "My stations") as a playable
  /// source; null when it has no stream address.
  PlaybackSource? savedSource(Station s) {
    String? url;
    String? art = s.favicon;
    if (s.source == sourceRadiko) {
      final id = s.stationUuid;
      if (id == null) return null;
      url = _radiko.livePlaylistUrl(id).toString();
      art = _radiko.artworkUrl(s.favicon)?.toString();
    } else {
      url = s.resolvedUrl ?? s.streamUrl;
    }
    if (url == null || url.isEmpty) return null;
    return PlaybackSource(
      kind: PlaybackKind.station,
      key: 'station:${s.id}',
      uri: url,
      title: s.name,
      artist: s.source == sourceRadiko ? 'Radiko' : s.country,
      artworkUri: art,
      stationId: s.id,
      isLive: true,
      extras: {
        'source': s.source,
        'stationName': s.name,
        if (s.source == sourceRadiko) ...{
          'radikoStationId': s.stationUuid,
          'stationLogo': art,
          'format': 'HLS · AAC',
        } else ...{
          'codec': s.codec,
          'bitrate': s.bitrate,
          'country': s.country,
          'homepage': s.homepage,
        },
      },
    );
  }

  /// Plays a saved station on its own.
  Future<void> playSaved(Station s) => playSavedList([s], s);

  /// Plays [tapped] with the other saved stations of [list] queued (in the
  /// order shown: My stations, then Favorites).
  Future<void> playSavedList(List<Station> list, Station tapped) async {
    final sources = <PlaybackSource>[];
    var index = -1;
    for (final s in list) {
      final src = savedSource(s);
      if (src == null) continue;
      if (s.id == tapped.id) index = sources.length;
      sources.add(src);
    }
    if (index < 0) {
      throw const StreamUrlException('This station has no stream address');
    }
    await _playList(sources, index);
  }

  Future<void> toggleRadikoFavorite(RadikoStation s) async {
    final id = await _saveRadiko(s);
    await _ref.read(stationRepositoryProvider).toggleFavorite(id);
  }

  Future<void> toggleRadioBrowserFavorite(RadioBrowserStation s) async {
    final id = await _saveRadioBrowser(s);
    await _ref.read(stationRepositoryProvider).toggleFavorite(id);
  }

  /// Adds or updates one of "My stations". Returns the row id.
  Future<int> saveCustom({
    Station? existing,
    required String name,
    required String streamUrl,
    String? logoUrl,
    String? genre,
    String? homepage,
  }) => _ref
      .read(stationRepositoryProvider)
      .upsertStation(
        source: sourceCustom,
        stationUuid:
            existing?.stationUuid ??
            'custom-${DateTime.now().microsecondsSinceEpoch}',
        name: name,
        streamUrl: streamUrl,
        resolvedUrl: streamUrl,
        favicon: logoUrl,
        tags: genre,
        homepage: homepage,
      );

  Future<void> deleteCustom(Station s) =>
      _ref.read(stationRepositoryProvider).deleteById(s.id);

  Future<void> unfavorite(Station s) =>
      _ref.read(stationRepositoryProvider).setFavorite(s.id, false);
}

final radioActionsProvider = Provider<RadioActions>(RadioActions.new);
