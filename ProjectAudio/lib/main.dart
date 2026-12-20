/// ProjectAudio bootstrap: opens the database, loads preferences and secrets,
/// registers the background audio handler, then runs the app shell.
library;

import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';

import 'core/constants.dart';
import 'core/services/prefs_service.dart';
import 'core/services/secure_settings.dart';
import 'core/services/storage_service.dart';
import 'core/ui/app_theme.dart';
import 'core/ui/motion.dart';
import 'data/audio/audio_playback_handler.dart';
import 'data/audio/audio_session_controller.dart';
import 'data/audio/equalizer.dart';
import 'data/audio/media_library.dart';
import 'platform/car_play_bridge.dart';
import 'data/db/app_database.dart';
import 'data/remote/radiko_api.dart';
import 'data/repositories/podcast_repository.dart';
import 'data/repositories/recording_repository.dart';
import 'data/repositories/station_repository.dart';
import 'data/repositories/track_repository.dart';
import 'data/scanner/music_scanner.dart';
import 'features/setup/setup_screen.dart';
import 'features/setup/storage_settings.dart';
import 'features/shell/app_shell.dart';

// ---------------------------------------------------------------- providers

final databaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});

/// The background audio handler (registered in main() before runApp).
final audioHandlerProvider = Provider<AudioPlaybackHandler>(
  (ref) => throw UnimplementedError('audioHandlerProvider not overridden'),
);

/// Keystore-backed secrets (Radiko proxy key, SoundCloud token). Loaded in
/// main() and injected with an override.
final secureSettingsProvider = Provider<SecureSettings>(
  (ref) => throw UnimplementedError('secureSettingsProvider not overridden'),
);

final storageServiceProvider = Provider<StorageService>(
  (ref) => StorageService.instance,
);

// ---------------------------------------------------------------- repositories

final trackRepositoryProvider = Provider<TrackRepository>(
  (ref) => TrackRepository(ref.watch(databaseProvider)),
);

final stationRepositoryProvider = Provider<StationRepository>(
  (ref) => StationRepository(ref.watch(databaseProvider)),
);

final podcastRepositoryProvider = Provider<PodcastRepository>(
  (ref) => PodcastRepository(ref.watch(databaseProvider)),
);

final recordingRepositoryProvider = Provider<RecordingRepository>(
  (ref) => RecordingRepository(ref.watch(databaseProvider)),
);

final musicScannerProvider = Provider<MusicScanner>(
  (ref) => MusicScanner(
    tracks: ref.watch(trackRepositoryProvider),
    prefs: ref.watch(prefsProvider),
    storage: ref.watch(storageServiceProvider),
  ),
);

/// Typed Radiko proxy client. Base URL comes from prefs, key from the
/// keystore; both are read on every call so Settings edits apply at once.
final radikoApiProvider = Provider<RadikoApi>((ref) {
  final secrets = ref.watch(secureSettingsProvider);
  final api = RadikoApi(
    prefs: ref.watch(prefsProvider),
    // The user's own key from Settings, else the built-in default.
    keyProvider: () {
      final k = secrets.radikoProxyKey;
      return k.isEmpty ? AppConstants.radikoDefaultProxyKey : k;
    },
  );
  ref.onDispose(api.close);
  return api;
});

/// Equalizer for all playback. Without the player's audio effects (iOS,
/// tests) it keeps settings but applies nothing; main() supplies them.
final equalizerProvider = Provider<EqualizerController>(
  (ref) => EqualizerController(prefs: ref.watch(prefsProvider)),
);

/// What Android Auto and CarPlay can browse (see data/audio/media_library).
final mediaLibraryProvider = Provider<MediaLibrary>(
  (ref) => MediaLibrary(
    tracks: ref.watch(trackRepositoryProvider),
    stations: ref.watch(stationRepositoryProvider),
    podcasts: ref.watch(podcastRepositoryProvider),
    resolver: ref.watch(playbackSourceResolverProvider),
  ),
);

final prefsProvider = Provider<PrefsService>((ref) {
  // Resolved in main() (or initPrefs() in tests) before runApp.
  return _prefsInstance!;
});

PrefsService? _prefsInstance;

Future<void> initPrefs() async {
  _prefsInstance = await PrefsService.create();
}

// ---------------------------------------------------------------- app

ThemeMode themeModeFromPrefs(PrefsService prefs) {
  switch (prefs.getString(PrefsService.kThemeMode)) {
    case 'light':
      return ThemeMode.light;
    case 'dark':
      return ThemeMode.dark;
    default:
      return ThemeMode.system;
  }
}

/// Light / dark / system; changed from Settings.
final themeModeProvider = StateProvider<ThemeMode>(
  (ref) => themeModeFromPrefs(ref.watch(prefsProvider)),
);

/// The user's Animations setting (Settings → Appearance). The phone's own
/// "remove animations" setting also turns motion off; see [ProjectAudioApp].
final animationsEnabledProvider = StateProvider<bool>(
  (ref) => ref.watch(prefsProvider).getBool(
    PrefsService.kAnimations,
    fallback: true,
  ),
);

class ProjectAudioApp extends ConsumerWidget {
  const ProjectAudioApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final userMotion = ref.watch(animationsEnabledProvider);
    // The phone's "remove animations" accessibility setting wins over the
    // app toggle. (No MediaQuery exists above MaterialApp, so read the
    // platform flag directly; it is re-read whenever the app rebuilds.)
    final osReduced = View.of(
      context,
    ).platformDispatcher.accessibilityFeatures.disableAnimations;
    final motion = userMotion && !osReduced ? Motion.on : Motion.off;
    return MaterialApp(
      title: AppConstants.appName,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(motion: motion),
      darkTheme: AppTheme.dark(motion: motion),
      themeMode: themeMode,
      // No cross-fade between light and dark while motion is off.
      themeAnimationStyle: motion.enabled ? null : AnimationStyle.noAnimation,
      builder: (context, child) => MotionScope(
        motion: motion,
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: !motion.enabled),
          child: child ?? const SizedBox.shrink(),
        ),
      ),
      home: ref.watch(setupDoneProvider)
          ? const AppShell()
          : const SetupScreen(),
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initPrefs();
  final prefs = _prefsInstance!;
  final secrets = await SecureSettings.load(prefs: prefs);
  // Folders chosen at first launch / in Settings.
  StorageService.instance.configure(
    storageRoot: prefs.getString(PrefsService.kStorageDir),
    youtubeDir: prefs.getString(PrefsService.kYtOutputDir),
  );

  // Audio focus (Android) / AVAudioSession (iOS): category playback, so
  // audio keeps going with the screen locked and the silent switch on.
  // just_audio then handles interruptions for us: it pauses for a call or
  // Siri and resumes afterwards when iOS says it should, ducks under
  // navigation prompts, and pauses on "becoming noisy" (headphones or
  // Bluetooth/car disconnected). Long-form route sharing lets iOS route
  // ProjectAudio like other music and podcast apps (AirPlay, car).
  final session = await AudioSession.instance;
  await session.configure(
    const AudioSessionConfiguration.music().copyWith(
      avAudioSessionRouteSharingPolicy:
          AVAudioSessionRouteSharingPolicy.longFormAudio,
    ),
  );

  final db = AppDatabase();
  // Equalizer + loudness boost on everything the player plays (Android).
  final equalizer = Platform.isAndroid ? AndroidEqualizer() : null;
  final loudness = Platform.isAndroid ? AndroidLoudnessEnhancer() : null;
  final player = AudioPlayer(
    audioPipeline: equalizer == null || loudness == null
        ? null
        : AudioPipeline(androidAudioEffects: [loudness, equalizer]),
  );

  // Registers the handler with the OS media session: lock screen,
  // notification, Bluetooth/headset buttons and the Android foreground
  // service all route through it.
  final handler = await AudioService.init<AudioPlaybackHandler>(
    builder: () => AudioPlaybackHandler(player: player, db: db, prefs: prefs),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'host.suteki.projectaudio.audio',
      androidNotificationChannelName: 'ProjectAudio playback',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
      androidNotificationIcon: 'drawable/ic_notification',
      // Same skips as the in-app buttons (lock screen, cars, headsets).
      rewindInterval: Duration(seconds: 10),
      fastForwardInterval: Duration(seconds: 30),
      // Android Auto: voice search, lists for folders, list rows for songs.
      androidBrowsableRootExtras: {
        'android.media.browse.SEARCH_SUPPORTED': true,
        'android.media.browse.CONTENT_STYLE_BROWSABLE_HINT': 1,
        'android.media.browse.CONTENT_STYLE_PLAYABLE_HINT': 1,
      },
    ),
  );
  await handler.init();
  final eq = EqualizerController(
    prefs: prefs,
    equalizer: equalizer,
    loudness: loudness,
  )..follow(handler.mediaItem);

  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      audioHandlerProvider.overrideWithValue(handler),
      secureSettingsProvider.overrideWithValue(secrets),
      equalizerProvider.overrideWithValue(eq),
    ],
  );
  // Cars browse the same library the app shows.
  handler.library = container.read(mediaLibraryProvider);
  if (Platform.isIOS) CarPlayBridge(handler).start();
  // Restore the persisted queue paused (no audio on cold start).
  unawaited(container.read(audioSessionControllerProvider).restore());

  runApp(
    UncontrolledProviderScope(
      container: container,
      child: const ProjectAudioApp(),
    ),
  );
}
