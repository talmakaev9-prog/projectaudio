/// Applying the user's storage choices (first-launch setup and Settings).
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/prefs_service.dart';
import '../../main.dart' show prefsProvider, storageServiceProvider;
import '../downloads/application/download_queue.dart' show downloadDirsProvider;
import '../files/presentation/files_tab.dart' show fileLocationsProvider;

/// Whether first-launch setup is finished. Only Android asks (other
/// platforms have no browsable shared storage).
final setupDoneProvider = StateProvider<bool>((ref) {
  final prefs = ref.watch(prefsProvider);
  return !Platform.isAndroid || prefs.getBool(PrefsService.kSetupDone);
});

/// Re-reads the folder prefs into [StorageService] and refreshes every
/// provider that caches a folder path.
void reloadStorageConfig(Ref ref) {
  final prefs = ref.read(prefsProvider);
  ref
      .read(storageServiceProvider)
      .configure(
        storageRoot: prefs.getString(PrefsService.kStorageDir),
        youtubeDir: prefs.getString(PrefsService.kYtOutputDir),
      );
  ref.invalidate(downloadDirsProvider);
  ref.invalidate(fileLocationsProvider);
}

class StorageSettings {
  StorageSettings(this._ref);
  final Ref _ref;

  PrefsService get _prefs => _ref.read(prefsProvider);

  String? get storageDir => _prefs.getString(PrefsService.kStorageDir);
  String? get youtubeOverride => _prefs.getString(PrefsService.kYtOutputDir);

  /// null = keep files in private app storage.
  Future<void> setStorageDir(String? dir) async {
    if (dir == null) {
      await _prefs.remove(PrefsService.kStorageDir);
    } else {
      await _prefs.setString(PrefsService.kStorageDir, dir);
    }
    reloadStorageConfig(_ref);
  }

  /// null = `<storage>/YouTube`.
  Future<void> setYoutubeDir(String? dir) async {
    if (dir == null) {
      await _prefs.remove(PrefsService.kYtOutputDir);
    } else {
      await _prefs.setString(PrefsService.kYtOutputDir, dir);
    }
    reloadStorageConfig(_ref);
  }

  Future<void> markSetupDone() async {
    await _prefs.setBool(PrefsService.kSetupDone, true);
    _ref.read(setupDoneProvider.notifier).state = true;
  }
}

final storageSettingsProvider = Provider<StorageSettings>(StorageSettings.new);
