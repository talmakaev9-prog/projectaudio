# STATE — ProjectAudio (24/7)

## Goal status
Steps 1–2 DONE (scaffold, persistence, audio engine wiring, queue restore). Radio Browser client done. Radiko proxy client done (cycle 11). Next: local music scanner.

## Done
- Cycle 1: pubspec, drift schema v1, core services (prefs, storage, filename utils), android/ios scaffolds.
- Cycle 2: JARVIS.md, verify.json; fixed main.dart/widget_test imports.
- Cycle 3–8: audio handler + 4 repositories + nav shell + tests.
- Cycle 9: analyze errors cleared (drift orderBy lambdas, companion naming, repeat modes, upsert-on-path). Verify PASS, 14/14 tests.
- Cycle 10:
  - `lib/data/audio/playback_source_resolver.dart` — resolves persisted queue keys (`track:<path>`, `station:<id>`, `episode:<id>`) → PlaybackSource via DB; drops dead rows; reads persisted keys from prefs.
  - `lib/data/audio/audio_session_controller.dart` — restores queue on start (paused) via handler.loadQueue; providers wired to databaseProvider/prefsProvider/audioHandlerProvider.
  - `audio_playback_handler.dart` — added `loadQueue(sources, index:)`: loads current item into player paused at saved position, no auto-play.
  - `main.dart` — `JustAudioBackground.init(...)` (beta.17 API: static init with config params, NOT AudioService.init+builder), handler built directly, ProviderContainer + UncontrolledProviderScope, restore() fired unawaited.
  - `lib/data/remote/radio_browser_client.dart` — mirror discovery (cached base → servers JSON list → DNS names, ping via /json/stats), search with per-mirror retry (`resolveMirror(exclude:)`), topVoted/topClicked, RadioBrowserStation/Query models.
  - `test/data/remote/radio_browser_client_test.dart` — 11 tests with MockClient + fake prefs. Verify PASS [E857], 25/25 tests.
- Cycle 11:
  - `lib/data/remote/radiko_api.dart` — typed Radiko proxy client: models (RadikoHealth/AreaInfo/Station/StationList/Programme), RadikoErrorCode enum + RadikoApiException with displayMessage/retryable, endpoints health/area/stations/now/schedule/testConnection, URL builders (apiUrl, livePlaylistUrl, timefreePlaylistUrl with verbatim ft/to, imageUrl) all appending `?k=`; 10 s JSON timeout; error mapping 401/403/451/502/400(invalid_station|invalid_params)/network/timeout.
  - PrefsService keys: `kRadikoBaseUrl`, `kRadikoProxyKey` (Settings-editable; default base = AppConstants.radikoProxyBase).
  - `test/data/remote/radiko_api_test.dart` — 26 tests (models, URL building incl. custom base + no-key case, endpoints, all error mappings). Verify PASS [E14], 26/26 radiko tests [E15].

## In progress
- Nothing mid-edit. Clean checkpoint. Next up: local music scanner.

## Next steps
1. Local music scanner: permission handling (READ_MEDIA_AUDIO), tag extraction (audio_metadata_reader pkg is in pubspec), cover art caching, wire into TrackRepository.upsertTracks.
2. Podcast RSS parser (xml pkg) + rss.com search client; download manager.
3. Stream recorder + Recordings UI; file manager ops.
4. Radiko/Radio Browser UI screens (station list, /now refresh ~60 s, programme guide, favorites).

## File map
- lib/main.dart — bootstrap: prefs, JustAudioBackground.init, handler, container, queue restore
- lib/data/db/app_database.dart(.g.dart) — drift schema v1 + codegen
- lib/data/audio/audio_playback_handler.dart — BaseAudioHandler+Queue/Seek, queue, loadQueue (paused restore), sleep timer, position persistence
- lib/data/audio/playback_source.dart / playback_source_resolver.dart / audio_session_controller.dart — source model, key resolution, cold-start restore
- lib/data/repositories/{track,station,podcast,recording}_repository.dart — all tested
- lib/data/remote/radio_browser_client.dart — mirror discovery + search (tested)
- lib/data/remote/radiko_api.dart — typed Radiko proxy client + models + exceptions (tested)
- lib/features/shell/app_shell.dart — 5-tab IndexedStack; tabs are PlaceholderTab stubs
- lib/core/services/{prefs_service,storage_service}.dart, lib/core/utils/filename.dart, lib/core/constants.dart

## Environment and traps
- Sandbox: /workspace/ProjectAudio@jarvis_work (NOT /workspace/ProjectAudio); Flutter 3.50.1 at /tools/flutter; pub-cache /tools/pub-cache.
- riverpod_generator analyzer crashes SDK 3.14 → hand-written providers only.
- No Android SDK/Xcode → verify = analyze + flutter test.
- drift 2.35.4: orderBy takes `OrderClauseGenerator<T>` lambdas; DoUpdate(update positional, target named).
- audio_service 0.18.19 repeat modes: none/one/all/group.
- just_audio_background 0.0.1-beta.17: `JustAudioBackground.init(channelId..., ...)` static — it installs its own handler and drives the default AudioPlayer; do NOT use AudioService.init(builder:) (that's the old API).
- Flutter 3.50 "material.dart → material_ui" deprecation infos are noise; ignore.
- Test quirk: IndexedStack keeps all tabs alive → use findsWidgets.
- PrefsService is a concrete class → fake in tests via `implements` + @override on every member (lint annotate_overrides).

## Decisions
- Riverpod over BLoC (JARVIS.md). Drift over Isar. Status enums as strings in text columns.
- Track upsert conflicts on path (unique), preserving playCount/lastPlayedMs across re-scans.
- Queue restore loads paused (no audio blast on cold start); user presses play.
- Radio Browser mirror order: cached base → servers JSON list → 4 DNS names; winner persisted in prefs.