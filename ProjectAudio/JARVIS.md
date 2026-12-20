# ProjectAudio — JARVIS.md

> Current status lives in PROGRESS.md; open decisions in QUESTIONS.md.

Unified, 100% local-first Flutter client for **local music**, **online radio**
(Radio Browser + Radiko via `radio.sutekihost.com`), **podcasts** (RSS.com
search, feed parsing, downloads) and a **local audio file manager**.
Android + iOS. Network only for metadata/search/streaming/downloads/recording;
everything else lives on-device.

## Stack & versions
- Flutter 3.50.1 stable / Dart SDK ^3.14.0 (sandbox: `/tools/flutter`)
- State: **Riverpod** (`flutter_riverpod` 2.6.x) — chosen over BLoC for less
  boilerplate and compile-safe DI. No code-gen annotations (riverpod_generator's
  bundled analyzer crashes on SDK 3.14; we write providers by hand).
- DB: **Drift** 2.28 (`drift_flutter`, `sqlite3_flutter_libs`), schema v1 in
  `lib/data/db/app_database.dart`. Codegen via `build_runner` (drift_dev only).
- KV: `shared_preferences` via `PrefsService`.
- Audio: `just_audio` + `audio_service` (handler registered via `AudioService.init`,
  `MainActivity` extends `AudioServiceActivity`) + `audio_session`; `rxdart` for streams.
  `just_audio_background` was removed (not pre-approved; conflicts with the custom handler).
- Secrets: `flutter_secure_storage` via `SecureSettings` (Radiko key, SoundCloud token).
- Downloads: youtubedl-android 0.18.1 (Kotlin `YtDlpPlugin`), yt-dlp args built in Dart
  (`features/downloads/domain/ytdlp_args.dart`, SoundCloud preset ported from scdl).
- Net/parsing: `dio`, `http`, `xml`, `mime`, `crypto`.
- Media/scan: `media_scanner` (Android), `permission_handler`, `file_picker`,
  `open_filex`.
- Tests: `flutter_test`, `mocktail`.

## Commands
```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs   # drift codegen
flutter analyze
flutter test
flutter build apk --debug        # (needs Android SDK; not in sandbox yet)
```
Sandbox project root: `/workspace/ProjectAudio@jarvis_work`.

## Layout (feature-first, data/domain/presentation per feature)
```
lib/
  main.dart                 # bootstrap: DB, prefs, audio handler, ProviderScope
  core/
    constants.dart          # storage dirs, formats, API endpoints/mirrors
    services/               # prefs_service, storage_service (dirs, sizes)
    utils/filename.dart     # sanitize, collision-free paths, timestamps
  data/db/app_database.dart # drift tables + AppDatabase
  data/repositories/        # track/station/podcast/recording repos
  domain/                   # models & interfaces as features grow
  features/                 # music/ radio/ podcasts/ files/ recordings/ shell
test/                       # unit tests per repo/service
```

## Conventions
- Repositories take `AppDatabase` (+ services) via constructor; expose plain
  methods + streams. Providers in each feature's `providers.dart`.
- Timestamps: epoch **milliseconds** ints (`*Ms`).
- Download/recording status stored as strings mapped by enums in db file.
- Filenames always through `sanitizeFileName` / `collisionFreePath`.
- Radio Browser mirrors probed with 4 s timeout, DNS resolve endpoint fallback.

## Known traps
- `riverpod_generator` bundled analyzer too old for Dart 3.14 → no codegen.
- Drift codegen output `app_database.g.dart` is gitignored? No — it IS committed
  (needed by analyze); regenerate after schema changes and bump schemaVersion.
- Sandbox has no Android SDK/Xcode: verify = analyze + unit tests only.
- Drift 2.35.4: `orderBy` takes lambdas — `..orderBy([(t) => OrderingTerm.asc(t.x)])`;
  `DoUpdate(update, target: [...])` with update positional; `insertOnConflictUpdate`
  returns Future<int> (no `.go()`).
- audio_service 0.18.19 repeat modes: none/one/all/group (no allAndShuffle).
- Flutter 3.50 emits "material.dart deprecated → material_ui" infos; material_ui is
  NOT a dependency — ignore these infos.
- Widget tests: IndexedStack keeps all tabs alive, so tab titles appear twice →
  use `findsWidgets`.