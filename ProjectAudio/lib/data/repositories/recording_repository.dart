/// Radio recordings library: start/stop bookkeeping and queries.
library;

import 'dart:io';

import 'package:drift/drift.dart';

import '../db/app_database.dart';

class RecordingRepository {
  RecordingRepository(this._db);
  final AppDatabase _db;

  /// Row status values (text column).
  static const statusRecording = 'recording';
  static const statusCompleted = 'completed';
  static const statusFailed = 'failed';

  /// Creates a row when a recording starts. Returns the id.
  Future<int> startRecording({
    required String source,
    required String stationName,
    required String streamUrl,
    required String filePath,
  }) {
    return _db
        .into(_db.recordings)
        .insert(
          RecordingsCompanion.insert(
            source: source,
            stationName: stationName,
            streamUrl: Value(streamUrl),
            filePath: filePath,
            startedMs: Value(DateTime.now().millisecondsSinceEpoch),
            status: const Value(statusRecording),
          ),
        );
  }

  /// Finalizes a recording: sets stop time, duration and file size.
  Future<void> stopRecording(int id) async {
    final row = await byId(id);
    if (row == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var size = 0;
    final file = File(row.filePath);
    if (file.existsSync()) size = await file.length();
    await (_db.update(_db.recordings)..where((r) => r.id.equals(id))).write(
      RecordingsCompanion(
        stoppedMs: Value(now),
        durationMs: Value(now - row.startedMs),
        sizeBytes: Value(size),
        status: Value(file.existsSync() ? statusCompleted : statusFailed),
      ),
    );
  }

  Stream<List<Recording>> watchAll() => (_db.select(
    _db.recordings,
  )..orderBy([(r) => OrderingTerm.desc(r.startedMs)])).watch();

  Future<List<Recording>> all() => (_db.select(
    _db.recordings,
  )..orderBy([(r) => OrderingTerm.desc(r.startedMs)])).get();

  Stream<Recording?> watchActive() => (_db.select(
    _db.recordings,
  )..where((r) => r.status.equals(statusRecording))).watchSingleOrNull();

  Future<Recording?> byId(int id) => (_db.select(
    _db.recordings,
  )..where((r) => r.id.equals(id))).getSingleOrNull();

  Future<void> rename(int id, String stationName) =>
      (_db.update(_db.recordings)..where((r) => r.id.equals(id))).write(
        RecordingsCompanion(stationName: Value(stationName)),
      );

  /// After the file was renamed / moved.
  Future<void> setFilePath(int id, String path) =>
      (_db.update(_db.recordings)..where((r) => r.id.equals(id))).write(
        RecordingsCompanion(filePath: Value(path)),
      );

  /// Deletes the row and (optionally) the file on disk.
  Future<void> delete(int id, {bool deleteFile = true}) async {
    final row = await byId(id);
    if (row == null) return;
    await (_db.delete(_db.recordings)..where((r) => r.id.equals(id))).go();
    if (deleteFile) {
      try {
        final f = File(row.filePath);
        if (f.existsSync()) await f.delete();
      } catch (_) {}
    }
  }

  /// Total bytes used by recordings rows.
  Future<int> totalSize() async {
    final rows = await all();
    return rows.fold<int>(0, (sum, r) => sum + r.sizeBytes);
  }
}
