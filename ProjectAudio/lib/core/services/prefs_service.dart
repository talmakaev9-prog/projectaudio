/// Key/value preferences (settings, last mirror, sleep timer, etc).
library;

import 'package:shared_preferences/shared_preferences.dart';

class PrefsService {
  PrefsService._(this._prefs);
  final SharedPreferences _prefs;

  static Future<PrefsService> create() async =>
      PrefsService._(await SharedPreferences.getInstance());

  // ---- keys ----
  static const kRadioBrowserBase = 'radio_browser_base';
  static const kRepeatMode = 'repeat_mode'; // off | all | one
  static const kSleepTimerEndsAt = 'sleep_timer_ends_at_ms';
  static const kSpeed = 'playback_speed';
  static const kVolume = 'playback_volume';
  static const kLastVolume = 'last_volume';
  static const kThemeMode = 'theme_mode'; // system | light | dark

  /// Animations on (default) / off. See core/ui/motion.dart.
  static const kAnimations = 'animations_enabled';
  static const kScanFolders = 'scan_folders'; // json list
  static const kRecordingFormat = 'recording_format';
  static const kQueueKeys = 'queue_keys'; // playback-source keys
  static const kQueueIndex = 'queue_index';
  static const kLastPlaylistId = 'last_playlist_id';
  static const kEqualizer = 'equalizer'; // json, see EqualizerController

  /// Set once the device Music/Download folders were added to the scan list
  /// (so a folder the user removes is not re-added on the next scan).
  static const kDeviceFoldersAdded = 'device_folders_added';

  // ---- Storage (first-launch setup) ----
  /// Folder for downloads, podcasts and recordings (unset = private).
  static const kStorageDir = 'storage_dir';

  /// Optional override for the YouTube download folder.
  static const kYtOutputDir = 'ytdlp_output_dir';
  static const kSetupDone = 'setup_done';

  /// Background-download prompt (battery whitelist): "don't ask again".
  static const kBatteryPromptDismissed = 'battery_prompt_dismissed';
  static const kNotificationsAsked = 'notifications_asked';

  // ---- Radiko proxy (editable in Settings) ----
  static const kRadikoBaseUrl =
      'radiko_base_url'; // default: AppConstants.radikoProxyBase
  /// Legacy plaintext location of the proxy key. The key now lives in
  /// [SecureSettings]; this is only read once to migrate old installs.
  static const kRadikoProxyKey = 'radiko_proxy_key';

  // ---- Downloader (yt-dlp / SoundCloud) ----
  static const kYtDefaultFormat = 'ytdlp_default_format'; // best|m4a|opus|mp3
  /// yt-dlp `--limit-rate` value ('' = unlimited), e.g. `1M`.
  static const kYtRateLimit = 'ytdlp_rate_limit';

  /// Seconds to wait between playlist videos (string int, '' = 0).
  static const kYtItemDelaySeconds = 'ytdlp_item_delay';

  /// Epoch ms of the last automatic yt-dlp update / "still maintained?" check.
  static const kYtLastAutoUpdate = 'ytdlp_last_auto_update';
  static const kYtLastStaleCheck = 'ytdlp_last_stale_check';

  /// Saved playlists kept in sync (JSON list).
  static const kSyncedPlaylists = 'synced_playlists';

  /// Hours between automatic playlist checks (string int).
  static const kPlaylistSyncHours = 'playlist_sync_hours';

  /// Scheduled recordings (JSON list).
  static const kDvrSchedule = 'dvr_schedule';

  String? getString(String key) => _prefs.getString(key);
  Future<void> setString(String key, String value) =>
      _prefs.setString(key, value);

  int getInt(String key, {int fallback = 0}) => _prefs.getInt(key) ?? fallback;
  Future<void> setInt(String key, int value) => _prefs.setInt(key, value);

  double getDouble(String key, {double fallback = 1.0}) =>
      _prefs.getDouble(key) ?? fallback;
  Future<void> setDouble(String key, double value) =>
      _prefs.setDouble(key, value);

  bool getBool(String key, {bool fallback = false}) =>
      _prefs.getBool(key) ?? fallback;
  Future<void> setBool(String key, bool value) => _prefs.setBool(key, value);

  List<String> getStringList(String key) => _prefs.getStringList(key) ?? [];
  Future<void> setStringList(String key, List<String> value) =>
      _prefs.setStringList(key, value);

  Future<void> remove(String key) => _prefs.remove(key);
}
