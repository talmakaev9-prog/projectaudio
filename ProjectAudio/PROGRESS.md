# PROGRESS — ProjectAudio

Read this first after any restart. (Older agent notes: `.jarvis/STATE.md`, `JARVIS.md`.)

## Current milestone
**M2 Local Music, M3 Radio, M5 Podcasts, M7 File Manager UIs built (2026-12-06)** on top of the
existing data layer, at the owner's request ("nothing is built out"). M1 + M6 passed the gate on the
owner's PC on 2026-12-06 (analyze clean, tests green, debug APK built). The new UI round was written
without an SDK: run the gate again.

Gate: `flutter pub get` → `dart run build_runner build --delete-conflicting-outputs` →
`flutter analyze` → `flutter test` → `flutter build apk --debug`.

## Done
- M1 scaffold (previous agent): Drift schema v1, prefs, storage, filename utils, audio handler,
  queue persistence/restore, Radio Browser client, Radiko proxy client (+ tests), music scanner (+ tests).
- 2026-12-05 review fixes:
  - Audio: removed `just_audio_background` (not pre-approved; it also demands a MediaItem tag on
    every source, which the handler never set). `AudioPlaybackHandler` is now registered with
    `AudioService.init`; `MainActivity` extends `AudioServiceActivity`; manifest declares the
    `AudioService` + `MediaButtonReceiver` and all permissions; `AudioSession` configured for music
    (just_audio handles duck/pause/resume + becoming-noisy). Saved speed restored on start.
    Local cover art is passed as `file://` URIs.
  - Radiko: default base fixed to `https://radio.sutekihost.com/v1/radiko`; proxy key moved to
    `flutter_secure_storage` (`SecureSettings`, with one-time migration from prefs); JSON calls also
    send `X-Proxy-Key`; restored Radiko queue items get a freshly built playlist URL.
  - `StorageService.humanBytes` printed the whole unit list; JSON timeout constant 20 s → 10 s;
    folders renamed to `Music/ Podcasts/ Recordings/ YouTube/ SoundCloud/`.
  - Nav shell now matches spec: Music, Radio, Podcasts, Downloads, Files, Settings.
  - iOS `UIBackgroundModes: audio`.
- M6 downloader:
  - Android engine: `YtDlpPlugin.kt` on youtubedl-android 0.18.1 (`library` + `ffmpeg`), method
    channel `projectaudio/ytdlp` (init/version/update/run/cancel) + progress event channel.
  - Dart: `MediaDownloader` interface (spec's `YoutubeDownloader`), `YtDlpArgs` (YouTube presets and
    a port of scdl 3.x's SoundCloud defaults), `YtDlpOutput` (progress/destination parsing, error
    classification), `DownloadQueueNotifier` (sequential queue, cancel/retry, partial playlist
    results, auto-index into Local Music), `MediaInfoService` (`-J --flat-playlist`).
  - UI: Downloads tab (paste/share link → info → format or SoundCloud options → queue), Settings tab
    (Radiko base URL/key/Test connection, yt-dlp version/update, default format, SoundCloud token,
    folder sizes). Android "Share → ProjectAudio" opens Downloads with the link.
  - SoundCloud Go+ guard: format selector `ba[format_id!*=preview]` rejects 30-second preview
    streams; such items fail as `subscriptionRequired` (not retryable) or are counted as skipped in
    playlists; the info card warns and disables Download for preview-only tracks.
  - Tests: args, output parsing, error mapping, MediaInfo parsing, queue state machine,
    SecureSettings migration, Radiko key/header, humanBytes, art URIs, widget test for the shell.

- 2026-12-06 UI round (owner request: no Downloads tab, built-in Radiko key, build everything out):
  - Nav: Music, Radio, Podcasts, Files, Settings + mini player above the bar. Tabs build lazily on
    first open. The downloader is a page (Music/Files toolbar, Settings, or Share → ProjectAudio).
  - Player: mini player, Now Playing (seek, repeat off/all/one, shuffle upcoming, speed, sleep
    timer, live/ICY titles), reorderable queue sheet; playback errors show a snackbar.
    Handler gained UI streams, play-next, shuffle, path sync and an error stream.
  - Music: Songs / Albums / Artists / Folders / Playlists, search, play/shuffle, play next, add to
    queue/playlist, playlist rename/reorder/delete, track details; scan with READ_MEDIA_AUDIO and
    automatic Music/Download/Podcasts device folders; Music folders screen. Scanner skips
    unreadable sub-folders and prunes songs from removed folders.
  - Radio: Favorites (both sources), Radiko (area, logos, /now every 60 s, greyed outside area,
    schedule with timefree replay, typed errors + retry), Browse (Radio Browser popular, search,
    genre chips; https streams only), star to favorite, station info.
  - Podcasts: search (iTunes Search API), add by RSS URL, show page (artwork, categories, about,
    copyable feed URL, follow/unfollow, refresh, All/Downloaded/Unplayed), episodes (play, play
    next, mark played, notes) and downloads (progress, pause/resume via Range, cancel, retry,
    delete), Downloaded tab. Tolerant RSS/Atom parser.
  - Files: app folders + music folders with sizes, sort, audio-only filter, multi-select move/copy/
    delete, rename (keeps extension), new folder, play; never overwrites; cross-volume move =
    copy → verify size → delete; changes synced to library, playlists, podcast downloads and queue.
  - Settings: built-in Radiko key (field empty = built-in), theme picker, music folders, downloader.
  - JSON from Radiko / Radio Browser decoded as UTF-8 (Japanese names were at risk of mojibake).
  - Tests: feed parser, file ops, new shell widget test.

- 2026-12-06 round 2 (owner requests):
  - First-launch setup: storage folder + scan folder (in-app folder browser, writability check,
    suggestions); stored in prefs (`storage_dir`, `scan_folders`, `setup_done`), editable in
    Settings. `StorageService.configure` points Music/YouTube/SoundCloud/Podcasts/Recordings at the
    chosen folder; older private folders stay scanned. Manifest: WRITE_EXTERNAL_STORAGE (≤ API 29)
    + requestLegacyExternalStorage for Android 10.
  - Downloader: YouTube playlists are listed in full (`-J --flat-playlist`), then downloaded one
    video per engine run → real "Video N of M", current title, item %, speed, size, ETA, per-item
    failed/skipped reasons, cancel between items. Single runs parse "Downloading item N of M",
    destination and stage lines. A run that saves nothing is FAILED (was "Done · 100 %"). yt-dlp
    writes to private staging and finished audio is moved into the output folder (Android rejects
    temp/thumbnail files in shared Music/). Output folder shown + changeable on the downloader page
    (`ytdlp_output_dir`). Info fetch turns "whole playlist" on for playlist links. SoundCloud
    archive moved to private storage.
  - Live radio: status pill (Connecting / Buffering / LIVE / Paused / Reconnecting / Error +
    Retry), auto-reconnect (5 tries, back-off) on drops/stream end; Radiko programme on air
    (title, host, art, time slot + progress, time left, description) polled every 60 s and at
    programme end, also pushed to the lock screen; ICY title + codec/bitrate/country for Radio
    Browser; timefree replays are seekable.
  - Recorder: Record button in the live player → `<Storage>/Recordings/<Station - Show>_<ts>.<ext>`;
    direct streams written as received (reconnects append), HLS by polling the playlist and
    appending new segments (key copied to same-host URLs; fMP4 refused with a message); format by
    content type / magic bytes; falls back to private storage if Android refuses the file type;
    Recordings screen (play, rename file, delete) from Radio and the player.
  - Now Playing: slides up, drag down anywhere (incl. from the top of the scroll content) to
    close; arrow button kept.
  - Tests: queue playlist flow / cancel / empty listing / "saved nothing", telemetry parsing,
    playlist listing, moveIntoPlace, recorder format sniffing + HLS parsing.

- 2026-12-06 round 3: **My stations** (add/edit/delete your own https streams; `.pls`/`.m3u`
  playlists resolved to the first https stream; Test button; stored as source `custom`, can be
  starred) in the "My radio" tab next to favorites. **Browse filters**: country, language and
  genre pickers (searchable, with station counts from `/json/countries|languages|tags`), format,
  minimum bitrate, sort (listened / voted / trending / quality / name / updated / random), active
  filters as removable chips. Fixed: genre chips sent `tags` (ignored by the API → no filtering),
  "top voted" sent `vote` instead of `votes`.

- 2026-12-06 round 4: **SD card support** — volumes detected via `getExternalStorageDirectories`
  (+ `/storage` listing); folder browser, setup and Files show "SD card"; SD/USB volumes are
  browsable in Files and selectable as scan folders; saving to an SD card offers "All files
  access" (MANAGE_EXTERNAL_STORAGE, new manifest permission) or the app's own folder on the card;
  Settings → Storage shows/requests the permission; Files explains permission denials. Podcast
  partial downloads moved to private storage (shared Music folders reject `.part` files).

- 2026-12-06 round 5: **Background work** — `BackgroundWorkService` (Kotlin foreground service,
  type dataSync, partial wake lock + Wi-Fi lock, progress notification "Downloading … · Video 4 of
  300 · 45% · 1.2MiB/s") driven by `BackgroundWork` (Dart, channel `projectaudio/background`);
  used by the download queue (stops when the queue empties) and the radio recorder (recording now
  survives without playback). Battery-optimization whitelist: prompt on the first playlist /
  profile download (Allow / Not now / Don't ask again), Settings tile with status + Allow
  (long-press opens the system list); notification permission asked on first download.
  Android 15 caps dataSync services at ~6 h per day (service stops cleanly on timeout).

- 2026-12-06 round 6:
  - **Duplicates** (Music ⋮ → Find duplicates): identical files (size → SHA-1), same YouTube video
    id, same cleaned title + artist with length within 3 s; overlapping matches merged; best copy
    kept (not a "(1)" copy, largest, most played, oldest); delete selected via FileOps + DB/queue
    sync. Audio fingerprinting not implemented (needs a native Chromaprint library).
  - **Playlist sync**: "Keep this playlist in sync" when queuing a YouTube playlist; saved list
    (prefs JSON) with auto on/off, Sync now / Sync all, remove; due playlists are queued on app
    start and hourly while the app runs (interval in Settings: 6 h – 1 week); only videos not yet
    in the playlist folder are downloaded.
  - **Queue controls**: per-job Pause / Resume (a paused playlist resumes skipping saved videos),
    Pause all / Resume all, "Retry failed (N)" builds a job with only failed / retryable skipped
    videos (no re-listing), rate-limit detection (429 / "not a bot") waits 60 s and retries the
    video once, Settings: speed limit (`--limit-rate`) and pause between playlist videos.
  - **DVR**: "Record this show" / "Save this show" in Radiko schedules; timefree stations are saved
    from the replay after the show ends (works even if the app was closed; 7-day window); other
    stations and Add timer (favorites / your own streams) record live with a keep-alive
    notification from 10 min before. Scheduled section in Recordings (status, progress, cancel).

- 2026-12-07 round 7 (written without an SDK: run the gate):
  - **Radio Next fixed.** Cause: every station was played as a one-item queue
    (`setQueue([station])`), so Next had nowhere to go. Stations now play with
    the list they were tapped in (My radio order, Radiko stations in your area,
    the filtered Browse results). Live queues wrap around like a dial; a
    station that doesn't answer is skipped ("Skipped 2 stations that didn't
    respond"), and if none answers the player stays on the last one, in error,
    with Retry. Loads carry a token, so rapid Next taps no longer show a false
    "Could not play" from the interrupted load, and stop() can't be undone by a
    late load. Next / Previous disable when there is nowhere to go. Restored
    Radiko queue items keep their station metadata (programme on air works
    after a cold start). Pure rules in `data/audio/queue_navigation.dart` (+ tests).
  - **Live player in one panel** (`player/presentation/live_player_view.dart`):
    station header (logo, name, area/format or country/codec/bitrate, favorite
    star, status pill, "Station 3 of 12"), on-air panel (programme art, title,
    host, time slot, description; ICY title for internet radio), transport,
    app volume with mute (remembered), recording banner, and one actions row
    (Record, Schedule, Sleep, Share, Recordings). Side by side on wide screens.
  - **Songs**: search, sort (title, artist, album, date added, length, most
    played; picking it again flips the order), filters (YouTube, SoundCloud,
    added this month, never played), Reset view. Long-press or Ctrl/⌘-click
    starts multi-select; Esc clears, Ctrl/⌘+A selects all; the app bar then
    offers Play, Add to queue, Play next, Add to playlist, Share, Delete.
    Right-click opens the song menu (now also Share and Delete from device).
  - **Files**: search in folder, right-click menus, Ctrl/⌘-click, select all /
    deselect all, batch Play / Play next / Add to queue / Copy / Share / Rename
    (single), Move, Delete.
  - **Delete with Undo** (Songs, Files): files move into a hidden `.pa-trash`
    folder beside them, the snackbar offers Undo for 6 s, then they are deleted
    and the library / podcasts / queue are synced. Leftovers from an app kill
    are purged when that folder is opened. The scanner now skips hidden folders.
  - **Sharing** (`share_plus`, clipboard fallback): songs and files (as files),
    playlists (as a track list), stations (radiko.jp page for Radiko — never the
    proxy URL with the key — else homepage / stream), shows (feed), episodes
    (audio URL), recordings, the current item in Now Playing.
  - **Podcast discovery**: top charts for the device region (US fallback),
    18 categories, search, a preview sheet (latest 5 episodes to play or queue
    without following, Follow, Share, All episodes).
  - Architecture: `FileSync` / `FileDeletion` providers replace the
    widget-level `applyFileChanges`; one `ItemAction` list feeds ⋮ menus and
    right-click; `SelectionController` + `SelectionShortcuts` shared by Songs and
    Files; Songs view state is pure (`applySongsView`).
  - Tests: queue navigation, songs view, share content, podcast directory
    parsing / ordering, trash stash / restore / purge, hidden-path skip.

- 2026-12-08 round 8 (written without an SDK: run the gate). Details and test
  checklist: `docs/GUIDE.md` sections 7–9.
  - **Discovery during YouTube downloads fixed.** Causes: per-line progress
    rebuilds + notification updates, a full library rescan after every
    playlist video (sync stat/cover work on the UI isolate), sequential
    Radio Browser mirror probing. Now: throttled progress (Kotlin 300 ms, Dart
    250 ms, notification 1 s), `MusicScanner.indexFiles`, covers hashed in
    the parse isolate, parallel mirror race + single-flight + 3-mirror cap,
    discovery HTTP client with connect timeout, `NetworkPriority` (downloads
    wait ≤ 8 s while browsing), RSS/JSON decoded in isolates, downloads on one
    background-priority native thread, Balanced 2 MB/s default speed limit.
  - **iOS / CarPlay / Android Auto.** Shared FlutterEngine (AppDelegate +
    SceneDelegate), CarPlay scene (`ios/Runner/CarPlay.swift`) +
    `CarPlayBridge`, `MediaLibrary` browse tree for both cars, handler
    getChildren / playFromMediaId / search / playFromSearch, Android Auto
    manifest meta-data, long-form iOS audio session, LIVE + skip buttons on
    the lock screen. CarPlay needs Apple's carplay-audio entitlement.
  - **Max Bass** preset with headroom (`planGains`: pre-amp = −peak boost,
    LoudnessEnhancer make-up as limiter), EQ card + "Prevent distortion".
  - **Swipe** left/right on mini player and Now Playing cover (`TrackSwipe`).
  - **Animations** setting + `core/ui/motion.dart` wired app-wide.
  - **New look**: `core/ui/app_theme.dart` (amber/ink, Space Grotesk), floating
    mini player, cover-tinted Now Playing.
  - Tests: discovery_http_test, media_library_test, planGains tests.

## Next
1. Run the gate on the PC (`flutter pub get` picks up `share_plus`) and fix
   whatever it reports.
2. M4 Recorder (stream + HLS segment recorder, foreground service, Recordings library). The
   Recordings folder already shows in Files.
3. M8 hardening: `MANUAL_TESTING.md`, recorder/downloader state-machine tests.

## Known issues / unimplemented (no silent stubs)
- **UI round not compiled yet** (no SDK in the agent workspace).
- `RecordingsTab` placeholder is unused.
- Podcast previews played from Discover aren't saved in the queue across a restart
  (they have no database row until you follow the show).
- Android 15+: dataSync foreground services get ~6 h per 24 h; when the limit hits, Retry the
  job: videos already in the playlist folder are skipped (matched by their `[videoId]`).
- Live DVR timers (non-timefree) need the app process alive at the start time (no AlarmManager
  wake-up yet); missed timers are marked "Missed".
- Plain-http radio streams and podcast files are not played/downloaded (cleartext is off per
  spec); http podcast URLs are retried as https. See QUESTIONS.md #10.
- Podcast episode resume uses the player's saved position (PlaybackPositions); the Episodes
  `positionMs` column is not updated yet, so there is no "x min left" label.
- Files can't browse SAF trees (no SAF dependency approved); device folders are plain paths
  readable with READ_MEDIA_AUDIO.
- SoundCloud: scdl's `--sync`, `--original-art`, `--original-name` and mutagen tagging are
  replaced by stock yt-dlp options. Cover embedding for Opus output is off.
- iOS downloader: `UnsupportedDownloader` (see QUESTIONS.md).
- Equalizer / Max Bass are Android-only (just_audio has no iOS effects).
- Android Auto browse rows can't show local `file://` covers (another
  process); Now Playing art in the car works.
