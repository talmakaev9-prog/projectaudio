# ProjectAudio maintainer guide

How the app is put together, where each piece lives, and what breaks when you
change it. Read this before editing playback, downloads or the platform code.

Status files: `PROGRESS.md` (what is done), `QUESTIONS.md` (decisions taken
with a default), `JARVIS.md` (stack, commands, older traps). This guide is the
map; those files are the log.

---

## 1. The mental model

ProjectAudio is one Flutter app with one audio player. Every feature ends in
the same place: a list of `PlaybackSource`s handed to `AudioPlaybackHandler`.

```
                    ┌──────────────── UI (features/*/presentation) ────────────────┐
                    │ Music  Radio  Podcasts  Files  Settings   MiniPlayer  NowPlaying │
                    └───────────────┬───────────────────────────────┬───────────────┘
                                    │ Riverpod providers            │ streams
                                    ▼ (features/*/application)      │ (player_providers)
 ┌────────────── data ──────────────────────────────┐               │
 │ repositories (drift DB)   remote clients          │               │
 │ Track/Station/Podcast/    RadioBrowserClient      │               │
 │ RecordingRepository       RadikoApi, PodcastService│              │
 │ MusicScanner              PodcastDirectory        │               │
 └──────────────┬───────────────────────────────────┘               │
                │ PlaybackSource (title, uri, key, artwork, kind)    │
                ▼                                                    │
        ┌──────────────────────── AudioPlaybackHandler ──────────────┴──┐
        │ queue, repeat, sleep timer, reconnect, position saving        │
        │ just_audio AudioPlayer ── AndroidEqualizer + LoudnessEnhancer │
        │ audio_service ── lock screen, notification, headset, cars     │
        │ MediaLibrary ── browse tree for Android Auto and CarPlay      │
        └───────────────────────────────────────────────────────────────┘

 Downloads run beside this, not through it:
 DownloadQueueNotifier ──method channel──▶ YtDlpPlugin.kt ──▶ python + yt-dlp process
        │ finished files                                            │ progress lines
        └──▶ MusicScanner.indexFiles ──▶ tracks table ──▶ Music tab  ◀┘ (throttled)
```

Four rules hold everywhere:

1. **One player, one handler.** `main()` builds the `AudioPlayer`, registers
   `AudioPlaybackHandler` with `AudioService.init`, and injects it with
   `audioHandlerProvider`. Nothing else creates a player. On iOS one
   `FlutterEngine` serves both the phone screen and CarPlay for this reason.
2. **Keys identify things.** `track:/path`, `station:12`, `episode:34`. The
   queue is persisted as keys; positions are saved per key;
   `PlaybackSourceResolver` turns keys back into sources on cold start and
   for the car browse tree.
3. **The database is the source of truth for the library.** UI watches drift
   streams; it never keeps its own copy of tracks, stations or episodes.
4. **Network and disk work stay off the UI isolate.** Big JSON, RSS and tag
   parsing run in background isolates; yt-dlp runs in its own process. When
   something janks, look for a `*Sync()` call or a large decode on the UI
   isolate first (section 5).

---

## 2. Folder map

| Path | What it does | Look here when… |
| --- | --- | --- |
| `lib/main.dart` | Bootstrap: prefs, secrets, audio session, DB, player + EQ, `AudioService.init`, provider overrides, car wiring, `ProjectAudioApp` (theme, motion) | the app won't start, a provider throws `UnimplementedError`, theme or animation switch |
| `lib/core/constants.dart` | Endpoints, timeouts, folder names, audio extensions | changing a timeout or API host |
| `lib/core/net/discovery_http.dart` | Discovery HTTP client, `NetworkPriority`, off-thread JSON decode | discovery is slow or stalls during downloads |
| `lib/core/services/` | `PrefsService` (all pref keys), `SecureSettings` (keystore), `StorageService` (folders), `BackgroundWork` (Android foreground service), permissions, SD-card volumes | a setting isn't saved, files land in the wrong folder, downloads die with the screen off |
| `lib/core/ui/app_theme.dart` | Colours, type scale, shapes, component themes, `SectionHeader` | anything visual shared by more than one screen |
| `lib/core/ui/motion.dart` | `Motion`, `MotionScope`, `context.motion`, instant page transitions | adding an animation; animations ignore the setting |
| `lib/core/ui/common.dart` | `Artwork`, `EmptyState`, `ErrorState`, dialogs, `showSnack`, formatters | shared widgets |
| `lib/data/audio/audio_playback_handler.dart` | The handler: queue, skip, completion, sleep timer, live reconnect, lock-screen controls, car browse callbacks | playback behaviour, Next/Previous, lock screen buttons |
| `lib/data/audio/equalizer.dart` | `EqPreset` (incl. Max Bass), `EqSettings`, `planGains` (headroom), `EqualizerController` | EQ sound, clipping, presets |
| `lib/data/audio/media_library.dart` | Browse tree for Android Auto and CarPlay | what cars show, what a car tap plays |
| `lib/data/audio/playback_source*.dart` | `PlaybackSource` and the key → source resolver | queue restore, Radiko URLs on restore |
| `lib/data/audio/audio_session_controller.dart` | Restores the saved queue paused at start | wrong item after restart |
| `lib/data/db/app_database.dart` | Drift schema (tracks, playlists, stations, podcasts, episodes, recordings, positions) | schema changes (then run build_runner, bump `schemaVersion`) |
| `lib/data/remote/` | `RadioBrowserClient` (mirrors, search, facets), `RadikoApi` (proxy) | radio search, mirror failures, Radiko |
| `lib/data/scanner/music_scanner.dart` | Full scan: walks your music folders, then adds files from Android's MediaStore (all SD-card music, plus anything in your folders the walk couldn't list). `indexFiles` for new downloads; tags and covers parsed in isolates | songs missing, SD card empty, covers missing, scans slow |
| `android/app/src/main/kotlin/…/MediaIndex.kt` | `projectaudio/media` channel: MediaStore audio paths on every volume | SD-card songs missing |
| `lib/features/downloads/` | yt-dlp args (`domain/ytdlp_args.dart`), output parsing (`ytdlp_output.dart`), the queue (`application/download_queue.dart`), playlist sync, share intent, downloader page | downloads, progress text, rate limits |
| `lib/features/radio/` | Radio tab: favorites, Radiko, Browse with filters, custom streams; `radio_providers.dart` turns stations into sources | radio UI and station playback |
| `lib/features/podcasts/` | Discover (charts, categories), search, show page, episode downloads (`podcast_providers.dart`), OPML | podcasts |
| `lib/features/music/` | Library views, playlists, duplicates | music library UI |
| `lib/features/files/` | File manager, move/copy/delete with undo, sync of paths into DB and queue | file operations |
| `lib/features/recording/` | Live recorder (direct + HLS) and DVR schedule | recordings |
| `lib/features/player/` | Mini player, Now Playing, live player, EQ screen, `TrackSwipe`, artwork palette | player UI |
| `lib/features/settings/settings_tab.dart` | All settings screens, incl. Animations | adding a setting |
| `lib/features/shell/app_shell.dart` | Bottom navigation, lazy tabs, tab fade, start-up hooks (playlist sync, DVR, share links) | navigation, start-up work |
| `lib/platform/car_play_bridge.dart` | Dart end of the CarPlay channel | CarPlay lists empty or stale |
| `android/app/src/main/kotlin/…/YtDlpPlugin.kt` | Runs yt-dlp (youtubedl-android), throttles progress | download engine errors |
| `android/app/src/main/kotlin/…/BackgroundWork.kt` | Foreground service + wake/Wi-Fi locks for long downloads and recordings | downloads stop in the background |
| `android/app/src/main/AndroidManifest.xml` | Permissions, AudioService (MediaBrowserService), Android Auto meta-data | Android Auto not listed, permissions |
| `ios/Runner/AppDelegate.swift` | Creates and runs the shared `FlutterEngine` | iOS start-up, plugin registration |
| `ios/Runner/SceneDelegate.swift` | Phone window around the shared engine | phone UI on iOS |
| `ios/Runner/CarPlay.swift` | CarPlay templates + channel | CarPlay UI |
| `ios/Runner/Info.plist`, `Runner.entitlements` | Scenes, background audio, CarPlay entitlement | CarPlay not listed, audio stops when locked |
| `test/` | Unit and widget tests, mirroring `lib/` | add one next to what you change |

---

## 3. Main flows

### 3.1 Radio Browser and podcast discovery → playback

```
RadioTab (Browse) ─watch─▶ browseResultsProvider ─▶ RadioBrowserClient.search(query)
                                                  │ NetworkPriority.run(…)
                                                  │ mirror: cached → race(list + DNS)
                                                  ▼
                                    List<RadioBrowserStation>
tap ─▶ RadioActions.playRadioBrowserList ─▶ upsert stations in DB ─▶ PlaybackSource(station)
     ─▶ handler.setQueue(all results, index) ─▶ just_audio setUrl ─▶ play
```

* **Mirrors.** `resolveMirror` probes the cached mirror first (one request).
  If it fails, it fetches the server list and pings every candidate in
  parallel; the first answer wins and is saved in prefs. Concurrent callers
  share one resolution (`_resolving`). A failing request tries at most three
  mirrors (`maxMirrorsPerRequest`), each with the 10 s request timeout.
* **Facets** (countries, languages, tags) are cached per session in
  `_facetCache`.
* **HTTPS only.** Cleartext is off app-wide; searches send `is_https=true`
  (QUESTIONS.md #10).
* **Podcasts.** `PodcastDirectory` (charts, categories, lookups) and
  `PodcastService` (search, feeds, OPML) use the same discovery client.
  Directory calls retry once after a timeout or a dropped connection. Feeds
  are parsed with `Isolate.run(parseFeed)`, so a feed with thousands of
  episodes doesn't freeze the UI. Following a show writes it and its episodes
  to the DB; the show page then watches the DB.
* **Errors** come back as `RadioBrowserException` / `PodcastException` with a
  sentence the UI shows in `ErrorState`, which has a Retry button.

### 3.2 YouTube and SoundCloud downloads

```
Downloads page ─▶ MediaInfoService.fetch (yt-dlp -J, id "info-…", quick pool)
              ─▶ enqueue(DownloadJob) ─▶ _pump (one job at a time)
                     │
   playlist: list entries ─▶ for each video:
                     │   NetworkPriority.waitForQuiet()   (≤ 8 s if someone is browsing)
                     │   _engineRun ─▶ YtDlpChannelDownloader.run ─▶ YtDlpPlugin.run
                     │        args: YtDlpArgs.* + --limit-rate (Balanced = 2M by default)
                     │        yt-dlp writes into  <cache>/staging/<runId>
                     │   progress line ─▶ Kotlin throttle (300 ms) ─▶ Dart _onProgress
                     │        ─▶ _pending ─▶ state every 250 ms ─▶ notification every 1 s
                     │   moveIntoPlace(staging → YouTube/ or SoundCloud/)
                     │   MusicScanner.indexFiles(saved files)  (only those files)
                     ▼
               job completed / failed / skipped items listed
```

* **Engine.** youtubedl-android bundles CPython, yt-dlp and ffmpeg. All
  arguments are built in Dart (`YtDlpArgs`). `YtDlpPlugin.kt` only runs them:
  downloads on one background-priority thread, info lookups and
  init/version/update on a separate pool of two.
* **Storage.** yt-dlp works in private staging because Android rejects
  `.part` and `.jpg` files in shared `Music/`. Finished audio is moved
  (copy + delete across volumes). Output folder: `StorageService`, override
  `ytdlp_output_dir`.
* **Progress text** is parsed from yt-dlp's lines (`YtDlpOutput`), not from
  the engine's percentage, which reads −1 or 0 between items.
* **Background.** `BackgroundWork` keeps a foreground service with a progress
  notification while the queue runs. Android 15 limits dataSync services to
  about 6 h per day.
* **Rate limiting** (HTTP 429, "not a bot"): the queue waits 60 s and retries
  that video once. "Pause between playlist videos" spaces requests out.
* **iOS** has no engine (`UnsupportedDownloader`, QUESTIONS.md #3).

### 3.3 Playback, EQ, lock screen, cars and interruptions

**Queue and loading.** `setQueue(sources, index)` → `_playIndex`. Each load
takes a token (`_loadToken`); a load that finishes after a newer one started
reports nothing (fast Next taps). Live queues wrap like a dial and skip
stations that don't answer. Songs start from the top; episodes and files of
20 minutes or more resume from the saved position.

**Lock screen, notification, headset, steering wheel.** audio_service mirrors
`playbackState`, `mediaItem` and `queue` to the OS: Android's MediaSession and
notification, iOS's `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`.
`_controls()` decides the buttons: −10 s / +30 s for episodes and long
files, previous / next otherwise. `MediaItem.isLive` hides the scrubber and
shows LIVE for radio. Intervals are set in `AudioServiceConfig` in `main()`.

**Interruptions.** `main()` configures `audio_session` as music playback
(iOS category `playback`, long-form route sharing; Android media usage with
audio focus). just_audio then pauses for calls and Siri and resumes when the
OS says it may, ducks under navigation prompts and pauses when headphones or
a car disconnect. Live radio that drops during or after an interruption is
reopened by `_reconnect()` (5 tries with back-off).

**Equalizer** (Android only; iOS has no just_audio effects):

```
EqualizerController (settings per target: music/radio/podcasts or one for all)
   └─ follow(handler.mediaItem) → active target → _apply()
         planGains(settings, phone's band centres)
            raw = preset curve at each band (log-frequency interpolation)
            preamp = −max(raw)            ← no band ever gains
            bands  = raw + preamp
            limiter = loudness + min(peak/2, 6 dB)   ← LoudnessEnhancer
         set bands, then limiter (lower one first when gain drops)
```

Android's `LoudnessEnhancer` compresses samples that would pass full scale
instead of clipping them, so it doubles as the limiter. With "Prevent
distortion" on (default), Max Bass's +12 dB at 30–100 Hz becomes "everything
else −12 dB, bass 0 dB, +6 dB make-up through the limiter". The sound has the
same shape, without the crackle. Long-press the EQ pill on Now Playing to
toggle Max Bass.

**Cars.** Both car systems browse `MediaLibrary`:

* **Android Auto:** `AndroidManifest.xml` declares the app a media app
  (`automotive_app_desc.xml`). audio_service's `AudioService` is a
  `MediaBrowserServiceCompat`; Android Auto calls it, and it calls the
  handler's `getChildren`, `playFromMediaId`, `search` and `playFromSearch`.
  Folder refreshes come from `subscribeToChildren` → `MediaLibrary.changes`
  (drift watch streams).
* **CarPlay:** `CarPlaySceneDelegate` (Swift) builds a tab bar of list
  templates and asks Dart for contents over `projectaudio/carplay`
  (`CarPlayBridge`). Taps call `play` and push `CPNowPlayingTemplate.shared`,
  which reads the same now-playing info and remote commands as the lock
  screen.

Playable ids carry their list (`playlist:3|track:/…`), so a tap queues that
list and the car's Next/Previous walk it.

Why not Media3's `MediaLibraryService`: audio_service already runs a
`MediaBrowserServiceCompat` with the media session around this exact player.
A Media3 service would need a second player or a bridge to this one, plus a
second copy of the queue logic. Android Auto supports both service types.

### 3.4 Settings

* Plain values: `PrefsService` (shared_preferences). Every key is a constant
  there; search for the constant to find every reader.
* Secrets (Radiko key, SoundCloud token): `SecureSettings` (keystore).
* Values the UI reacts to live are mirrored in `StateProvider`s initialised
  from prefs: `themeModeProvider`, `animationsEnabledProvider`. The settings
  tile sets the provider **and** writes the pref.
* EQ: one JSON blob under `equalizer` (`EqualizerController._save`), incl.
  `preventClipping` per setting.
* Downloads: `ytdlp_rate_limit` (unset = Balanced 2M, `none` = unlimited),
  item delay, sync interval, default format, output folder.

**Animations switch.** `ProjectAudioApp` computes one `Motion` (user switch
AND NOT the phone's "remove animations"). It:

1. passes it to `AppTheme`, which swaps page transitions for
   `InstantPageTransitionsBuilder` (route duration 0) and ink ripples for
   `NoSplash`;
2. sets `themeAnimationStyle` to no animation;
3. puts `MotionScope` above the navigator and sets
   `MediaQuery.disableAnimations`.

Code reads durations from `context.motion` (`fast` 150 ms, `medium` 250 ms,
`slow` 350 ms, or zero), sheets and dialogs pass `context.motion.sheet` /
`.dialog`, and controllers created in `initState` use `MotionScope.read`.

---

## 4. Adding things

| To add… | Do this |
| --- | --- |
| A setting | Key in `PrefsService`; tile in `settings_tab.dart`; if the UI must react live, a `StateProvider` seeded from prefs (see `animationsEnabledProvider`) |
| An animation | Durations from `context.motion`, curves `motion.enter/exit/settle`. Animate transform and opacity, not size or padding, in anything that runs per frame |
| A bottom sheet or dialog | Pass `sheetAnimationStyle: context.motion.sheet` / `animationStyle: context.motion.dialog` |
| An EQ preset | Add an `EqPreset` (Hz, dB points) to `EqPreset.all`. Headroom is automatic |
| A car folder | New id in `MediaLibrary.children` and `_sourcesFor`; add a tab in `CarPlay.swift` `tabs` if CarPlay should show it at the top (max 4 tabs) |
| A playable kind | `PlaybackKind`, a key prefix, a branch in `PlaybackSourceResolver.resolve` |
| A discovery endpoint | Create its client with `createDiscoveryClient()`, wrap user-facing calls in `NetworkPriority.run`, decode with `decodeJsonOffThread` |
| A DB column | Edit `app_database.dart`, bump `schemaVersion` + migration, run build_runner |

---

## 5. Concurrency, lifecycle and traps

**Isolates and threads**

* UI isolate: widgets, Riverpod, the handler, drift calls (drift runs SQL on
  its own isolate; awaiting it is fine).
* Background isolates: tag parsing + cover hashing (`compute`, 8 at a time),
  RSS parsing and large JSON (`Isolate.run`).
* Android threads: yt-dlp downloads (1 thread), quick engine calls (2), the
  main looper for channel results. The yt-dlp process itself is a separate
  Linux process.
* iOS: the engine runs from launch (AppDelegate), even with no window.

**Lifecycle**

* Android may start the app headless (Android Auto, a media button):
  audio_service runs `main()` without an activity. `main()` therefore must
  not need a `BuildContext` and must finish wiring the handler
  (`handler.library`) before anything asks for it.
* iOS CarPlay may connect before Dart is ready; `CarPlay.swift` retries list
  loads for 10 seconds.
* Tabs are built on first open (`_visited`) and kept alive by the
  `IndexedStack`. Radio and Podcasts make no requests until opened.

**Smooth animation rules** (what fixed the lag in round 8b)

* Drive per-frame motion with a `ValueNotifier` / `AnimationController` and
  an `AnimatedBuilder` or `ValueListenableBuilder` whose `child` is built
  once. Never `setState` a whole screen per drag frame.
* Move things with `Transform`, not padding, size or position. Avoid
  `Opacity` on large or animated subtrees: anything between 0 and 1 renders
  the subtree offscreen each frame. Use `FadeTransition` on small widgets, or
  a scale instead.
* Put `RepaintBoundary` around things that tick (seek bar, mini progress) and
  around expensive paints that don't (cover with a blurred shadow).
* Keep UI-thread work out of animation windows: the cover colour extraction
  waits 400 ms and samples 48 px.
* Ripples use `InkRipple`; Material 3's `InkSparkle` shader stutters on many
  Android GPUs.
* Judge smoothness in profile or release builds only (`flutter run
  --profile`). Debug builds run unoptimised Dart and always stutter.

**Traps**

1. **Never run a full scan per download.** `MusicScanner.scan()` walks every
   music folder. The download queue uses `indexFiles(paths)`. Running `scan()`
   per video was the main cause of the discovery stall (section 7).
2. **Don't publish per-line state.** yt-dlp prints dozens of lines a second.
   Any new telemetry belongs in `_queueProgress`, which coalesces.
3. **No `*Sync` file calls on the UI isolate in loops.** One `existsSync` is
   fine; a `statSync` per library file is not. Use `await file.stat()` or an
   isolate.
4. **`.timeout()` doesn't cancel the request.** The socket stays busy until
   the server answers or the connect timeout hits; that's why the discovery
   client sets `connectionTimeout`.
5. **Load tokens.** Anything in the handler that awaits during a load must
   re-check `token != _loadToken` afterwards, or a stale load plays.
6. **One engine on iOS.** Don't put a `FlutterViewController` in a storyboard
   or set `UIMainStoryboardFile`: it starts a second engine with its own
   player. The phone scene uses `AppDelegate.sharedEngine`.
7. **The EQ exists after the first load.** Android creates the effect with
   the audio session; `bands()` returns null until something has played.
8. **Line endings.** Some files are CRLF, some LF. Keep each file's style;
   mixed endings make diffs unreadable.
9. **Drift codegen.** `app_database.g.dart` is committed. Regenerate after
   schema edits or analyze fails.
10. **Radiko URLs** are never stored; they're rebuilt with the key on every
    play and restore (`PlaybackSourceResolver`).
11. **Local artwork in Android Auto.** Browse rows pass `file://` covers,
    which Android Auto can't read from another process; those rows show no
    image. Now Playing art in the car works (audio_service sends a bitmap).
    A FileProvider would fix the rows if it matters.
12. **`Isolate.run` / `compute` closures must not live inside a method of a
    class that holds the DB or a client.** A closure shares its method's
    context, so it drags `this` along and the isolate send fails ("Illegal
    argument in isolate message"). Put the call in a top-level function that
    takes plain data (see `_parseFeedOffThread` in `podcast_service.dart`).
13. **Binary files and line-ending tools.** A CRLF→LF conversion run over
    a `.ttf` deletes bytes and corrupts glyphs (round 8 shipped a font that
    drew "Music" as "Musc"). Only convert text files.
14. **SD cards on Android 11+.** Plain directory listing of a card can come
    back empty under scoped storage. The scanner uses MediaStore for cards;
    keep it that way. Songs only show there after Android's own media
    scanner has indexed the card (usually seconds after inserting it).
15. **Release builds shrink code (R8).** Libraries that load classes by
    name break only in release. `android/app/proguard-rules.pro` keeps
    youtubedl-android, Commons Compress, Jackson and audio_service;
    `res/raw/keep.xml` keeps the notification icon (named only from Dart).
    The app also asks for notification permission at start (Android 13+);
    without it some phones hide the playback notification and lock-screen
    player. Add rules when something works in debug but not in release.
16. **Animations that ignore the switch** are bugs: use `context.motion`.
    Flutter-internal micro-animations (switch thumbs, scroll physics) keep
    their defaults; scroll flings must keep physics or scrolling breaks.

---

## 6. Platform setup

### Android

Nothing extra for the phone. Android Auto: install Android Auto on the
phone. For a sideloaded build, enable Android Auto developer mode (tap the
version 10 times) and turn on **Unknown sources**, or use the Desktop Head
Unit (DHU) from the SDK manager: `desktop-head-unit` after starting the head
unit server in Android Auto's developer settings.

### iOS

* Background audio: `UIBackgroundModes` → `audio` (already set).
* Lock screen and Control Center: nothing to configure; audio_service does it.
* CarPlay:
  1. Request the CarPlay **audio** entitlement from Apple
     (developer.apple.com/contact/carplay).
  2. When granted, regenerate your provisioning profile, then in Xcode →
     Runner → Build Settings set **Code Signing Entitlements** to
     `Runner/Runner.entitlements` (the file is already in the project). Until
     then leave it unset: a device build with an entitlement the profile
     lacks fails to sign.
  3. Test in Xcode's Simulator: I/O → External Displays → CarPlay.

---

## 7. This round: what changed and why

**Discovery stalled during YouTube downloads.** Three causes, all in the
code:

| Cause | Where | Fix |
| --- | --- | --- |
| Every yt-dlp line → main-looper post → Dart state rebuild → notification update over a channel | `YtDlpPlugin.kt`, `download_queue.dart` `_onProgress`/`_reportBackground` | Kotlin passes progress lines at most every 300 ms per run; Dart publishes state every 250 ms and the notification every 1 s |
| Full library rescan after every playlist video, with `statSync`, cover parsing and SHA-1 on the UI isolate | `libraryIndexerProvider` → `MusicScanner.scan()` | `indexFiles(paths)` parses only the new files; covers are hashed and written inside the parse isolate; full scans use async `stat` |
| Sequential mirror probing (8 s list + 6 s per ping, up to 6 retries per request) | `RadioBrowserClient` | Cached mirror first, then parallel race; single-flight resolution; 3 mirrors per request max; facet cache |

Plus: a separate discovery HTTP client with a 6 s connect timeout,
`NetworkPriority` (downloads wait up to 8 s while someone browses), retry once
for directory calls, JSON and RSS decoding in isolates, downloads on one
background-priority native thread, and a Balanced 2 MB/s default speed limit
(Settings → Download speed limit → Unlimited to undo).

**iOS / CarPlay / Android Auto.** Shared engine (AppDelegate +
SceneDelegate), CarPlay scene and channel, `MediaLibrary` browse tree used by
both car systems, handler browse/search callbacks, Android Auto manifest
entries, long-form iOS audio session, LIVE flag and skip buttons on the lock
screen.

**Max Bass.** New preset, `planGains` headroom + limiter, Max Bass card and
"Prevent distortion" switch in the EQ screen, long-press toggle on Now Playing.

**Swipe to change track.** `TrackSwipe` on the mini player and the Now Playing
cover.

**Motion.** `motion.dart`, Settings → Appearance → Animations, all sheets,
dialogs, tabs, the player route, the live dot and the tab fade wired to it.

**Look.** `AppTheme` (amber on warm ink, Space Grotesk titles), floating mini
player, cover-tinted Now Playing, round play button, action pills, section
headers, empty states.

---

## 8. Build order

Apply and verify in this order; each step builds on the previous one.

1. Back up or commit your current tree (`git init && git add -A && git commit`
   if it isn't a repo yet).
2. Copy the changed files in (or `git apply round-2026-12-08.patch`).
3. `flutter pub get` (new font asset in `pubspec.yaml`; no new packages).
4. `dart run build_runner build --delete-conflicting-outputs` (no schema
   change this round; run it anyway, it's the gate).
5. `flutter analyze`. Fix anything it reports before going further.
6. `flutter test`.
7. `flutter build apk --debug`, install, run the Android checklist below.
8. iOS (on a Mac): `cd ios && pod install` if you use CocoaPods, open
   `Runner.xcworkspace`, build to a device or simulator, run the iOS list.
9. CarPlay: only after the entitlement step in section 6.

---

## 9. Test checklist

**Discovery during downloads**

- [ ] Queue a YouTube playlist of 20+ videos. While it runs, open Radio →
      Browse, change country and genre, search. Results appear within a few
      seconds; scrolling stays smooth.
- [ ] Same in Podcasts → Discover (charts, a category, a search, open a show).
- [ ] While you browse, the next playlist video waits; it starts within a
      few seconds of you stopping (8 s at most).
- [ ] Airplane mode on during Browse: an error with Retry shows within
      ~15 s, not minutes.
- [ ] Downloaded songs appear in Music without a manual scan.

**iOS**

- [ ] Play a song, lock the phone: audio continues; lock screen shows title,
      art, scrubber; play/pause/next work.
- [ ] Play radio: lock screen shows LIVE and no scrubber.
- [ ] Play an episode: lock screen shows −10 / +30.
- [ ] Phone call or Siri mid-song: pauses, resumes afterwards.
- [ ] Unplug headphones / disconnect Bluetooth: pauses.

**CarPlay** (simulator or car)

- [ ] ProjectAudio appears on the CarPlay home screen.
- [ ] Tabs Stations / Playlists / Podcasts / Songs list content.
- [ ] Tapping a station plays it and opens Now Playing; Next goes to the next
      favorite.
- [ ] A playlist song queues the playlist; steering-wheel next/previous work.
- [ ] Favorite a station on the phone: the Stations tab updates.
- [ ] Launch from CarPlay with the app closed: lists load.

**Android Auto** (DHU or car)

- [ ] ProjectAudio is listed under media apps.
- [ ] Root folders list; a playlist and a show open; items play.
- [ ] "Play <station name> on ProjectAudio" by voice plays it.
- [ ] Notification and steering-wheel buttons work.

**Max Bass**

- [ ] EQ → Max Bass on: bass clearly louder; headroom line reads
      "pre-amp −12.0 dB, limiter +6.0 dB".
- [ ] Play a loud, bass-heavy master at full volume: no crackle.
- [ ] Turn "Prevent distortion" off on the same song: crackle may appear
      (confirms the protection works).
- [ ] Long-press the EQ pill on Now Playing: toggles Max Bass, label changes.
- [ ] Restart the app: Max Bass is still selected.

**Swipe**

- [ ] Mini player: swipe left → next, swipe right → previous; a short drag
      springs back; haptic tick at the threshold.
- [ ] Now Playing cover: same; dragging the seek bar never changes track.
- [ ] Vertical scroll on Now Playing and drag-down-to-close still work.
- [ ] Last song with Repeat off: swiping left rubber-bands, nothing happens.

**Animations off**

- [ ] Settings → Appearance → Animations off. Opening pages, Now Playing,
      sheets, dialogs, tab switches and swipes are instant; no ripples;
      the recording dot stops blinking.
- [ ] Restart: still off.
- [ ] Phone "Remove animations" on: the switch shows off and disabled.

**Radio tabs**

- [ ] Radio opens on Browse; order is My radio · Browse · Radiko.
