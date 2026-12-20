/// Drift database: tracks, albums, artists, playlists, stations, favorites,
/// podcasts, episodes, downloads, recordings, playback positions.
library;

import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';
import 'package:path_provider/path_provider.dart';

part 'app_database.g.dart';

// ---------------------------------------------------------------- tables

class Tracks extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get path => text().withLength(min: 1).unique()();
  TextColumn get title => text().nullable()();
  TextColumn get artist => text().nullable()();
  TextColumn get album => text().nullable()();
  TextColumn get genre => text().nullable()();
  IntColumn get trackNumber => integer().nullable()();
  IntColumn get discNumber => integer().nullable()();
  IntColumn get year => integer().nullable()();
  IntColumn get durationMs => integer().nullable()();
  TextColumn get coverPath => text().nullable()();
  IntColumn get sizeBytes => integer().nullable()();
  IntColumn get dateModifiedMs => integer().nullable()();
  IntColumn get playCount => integer().withDefault(const Constant(0))();
  IntColumn get lastPlayedMs => integer().nullable()();
  IntColumn get addedMs => integer().withDefault(const Constant(0))();
}

class Playlists extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().unique()();
  IntColumn get createdMs => integer().withDefault(const Constant(0))();
}

class PlaylistItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get playlistId => integer().references(Playlists, #id)();
  IntColumn get trackId => integer().references(Tracks, #id)();
  IntColumn get position => integer().withDefault(const Constant(0))();
}

/// Radio stations from either source (radio_browser | radiko).
class Stations extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get source => text()(); // radio_browser | radiko
  TextColumn get stationUuid =>
      text().nullable()(); // rb stationuuid / radiko id
  TextColumn get name => text()();
  TextColumn get streamUrl => text().nullable()();
  TextColumn get resolvedUrl => text().nullable()();
  TextColumn get homepage => text().nullable()();
  TextColumn get favicon => text().nullable()();
  TextColumn get codec => text().nullable()();
  IntColumn get bitrate => integer().nullable()();
  TextColumn get language => text().nullable()();
  TextColumn get country => text().nullable()();
  TextColumn get tags => text().nullable()();
  IntColumn get voteCount => integer().withDefault(const Constant(0))();
  IntColumn get clickCount => integer().withDefault(const Constant(0))();
  BoolColumn get favorite => boolean().withDefault(const Constant(false))();
  IntColumn get lastPlayedMs => integer().nullable()();
  IntColumn get addedMs => integer().withDefault(const Constant(0))();

  @override
  List<Set<Column>> get uniqueKeys => [
    {source, stationUuid},
  ];
}

/// Live ICY metadata cache per station (current song title).
class StationMeta extends Table {
  IntColumn get stationId => integer().references(Stations, #id)();
  TextColumn get icyTitle => text()();
  IntColumn get updatedMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {stationId};
}

class Podcasts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get feedUrl => text().unique()();
  TextColumn get title => text().nullable()();
  TextColumn get author => text().nullable()();
  TextColumn get artworkUrl => text().nullable()();
  TextColumn get description => text().nullable()();
  TextColumn get categories => text().nullable()(); // csv
  IntColumn get subscribedMs => integer().withDefault(const Constant(0))();
}

enum DownloadStatus { queued, downloading, paused, completed, failed }

class Episodes extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get podcastId => integer().references(Podcasts, #id)();
  TextColumn get guid => text()();
  TextColumn get title => text()();
  TextColumn get description => text().nullable()();
  TextColumn get enclosureUrl => text()();
  IntColumn get publishMs => integer().nullable()();
  IntColumn get durationMs => integer().nullable()();
  IntColumn get positionMs => integer().withDefault(const Constant(0))();
  BoolColumn get completed => boolean().withDefault(const Constant(false))();
  // Download state
  TextColumn get localPath => text().nullable()();
  TextColumn get downloadStatus =>
      text().withDefault(const Constant('queued'))();
  IntColumn get downloadedBytes => integer().withDefault(const Constant(0))();
  IntColumn get totalBytes => integer().nullable()();
  TextColumn get errorText => text().nullable()();
  IntColumn get addedMs => integer().withDefault(const Constant(0))();

  @override
  List<Set<Column>> get uniqueKeys => [
    {podcastId, guid},
  ];
}

class Recordings extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get source => text()(); // radio_browser | radiko
  TextColumn get stationName => text()();
  TextColumn get streamUrl => text().nullable()();
  TextColumn get filePath => text().unique()();
  IntColumn get startedMs => integer().withDefault(const Constant(0))();
  IntColumn get stoppedMs => integer().nullable()();
  IntColumn get durationMs => integer().nullable()();
  IntColumn get sizeBytes => integer().withDefault(const Constant(0))();
  TextColumn get status => text().withDefault(const Constant('recording'))();
}

/// Playback position per source+key (track path, station id, episode id).
class PlaybackPositions extends Table {
  TextColumn get key => text()(); // e.g. track:/path, station:12, episode:34
  IntColumn get positionMs => integer().withDefault(const Constant(0))();
  IntColumn get updatedMs => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {key};
}

// ---------------------------------------------------------------- database

@DriftDatabase(
  tables: [
    Tracks,
    Playlists,
    PlaylistItems,
    Stations,
    StationMeta,
    Podcasts,
    Episodes,
    Recordings,
    PlaybackPositions,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(_open());
  AppDatabase.forTesting(super.executor);

  static QueryExecutor _open() {
    return driftDatabase(
      name: 'projectaudio',
      native: const DriftNativeOptions(
        databaseDirectory: getApplicationSupportDirectory,
      ),
    );
  }

  @override
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration =>
      MigrationStrategy(onCreate: (m) => m.createAll());
}

/// Helper to map download status strings.
DownloadStatus downloadStatusFromString(String s) => DownloadStatus.values
    .firstWhere((e) => e.name == s, orElse: () => DownloadStatus.queued);
