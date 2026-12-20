/// App-wide constants: storage layout, supported formats, API endpoints.
library;

class AppConstants {
  AppConstants._();

  static const appName = 'ProjectAudio';

  // ---- Storage directories (created under app documents) ----
  static const recordingsDirName = 'Recordings';
  static const podcastsDirName = 'Podcasts';
  static const musicDirName = 'Music';
  static const youtubeDirName = 'YouTube';
  static const soundcloudDirName = 'SoundCloud';
  static const cacheDirName = 'cache';

  /// Cover images of YouTube downloads, `<video id>.jpg`, inside the cache.
  static const youtubeCoversDirName = 'youtube-covers';

  // ---- Supported audio formats ----
  static const audioExtensions = <String>{
    '.mp3',
    '.flac',
    '.aac',
    '.m4a',
    '.ogg',
    '.oga',
    '.opus',
    '.wav',
    '.wma',
    '.ts',
    '.webm',
    '.mp4',
  };

  static bool isAudioFile(String path) {
    final ext = path.split('.').last.toLowerCase();
    return audioExtensions.contains('.$ext');
  }

  // ---- Radio Browser ----
  /// Mirrors are tried in order; each mirror is probed with a short timeout.
  static const radioBrowserMirrors = <String>[
    'https://de1.api.radio-browser.info',
    'https://nl1.api.radio-browser.info',
    'https://at1.api.radio-browser.info',
    'https://fi1.api.radio-browser.info',
    'https://us1.api.radio-browser.info',
    'https://jp1.api.radio-browser.info',
  ];

  /// DNS-based discovery endpoint (returns JSON array of hostnames).
  static const radioBrowserDns =
      'https://all.api.radio-browser.info/json/servers/resolve';

  static const radioBrowserUserAgent = 'ProjectAudio-1.0 (flutter)';

  // ---- Radiko proxy (self-hosted) ----
  /// Default proxy base; editable in Settings. Includes the API prefix.
  /// Point this (or the Settings field) at your own Radiko proxy.
  static const radikoProxyBase = 'https://radiko-proxy.example.com/v1/radiko';

  /// Optional built-in proxy key, used when none is saved in Settings.
  /// Left empty in the public source: never commit a real key here, since
  /// anyone who unpacks the APK can read it.
  static const radikoDefaultProxyKey = '';

  // ---- Podcast search ----
  /// Apple's keyless iTunes Search API (RSS.com has no public search API);
  /// every result carries the show's RSS feed URL.
  static const podcastSearchUrl = 'https://itunes.apple.com/search';

  // ---- RSS.com ----
  static const rssComSearchUrl = 'https://api.rss.com/v2/podcasts/search';
  static const rssComUserAgent = 'ProjectAudio-1.0 (flutter)';

  // ---- Playback ----
  static const defaultSleepTimerMinutes = 60;
  static const speedMin = 0.5;
  static const speedMax = 3.0;

  // ---- Misc ----
  /// Timeout for every JSON call (spec: 10 s).
  static const requestTimeout = Duration(seconds: 10);
  static const mirrorProbeTimeout = Duration(seconds: 4);
}
