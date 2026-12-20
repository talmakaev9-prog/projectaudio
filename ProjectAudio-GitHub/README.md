# ProjectAudio

A local-first audio app for Android (and iOS, partly), built with Flutter. It brings local music,
internet radio, Japanese radio (Radiko), podcasts, radio recording, YouTube/SoundCloud audio
downloads and an audio file manager together in one app.

Your library, playlists, playback positions, downloads, recordings and settings stay on the
device. The app has no backend, no account and no analytics. It uses the network only to search,
stream and download.

## Status

This is a work in progress, shared so others can use it and build on it.

- **Android** is the main target and the most complete.
- **iOS** builds, but the YouTube/SoundCloud downloader is disabled there (see
  [QUESTIONS.md](QUESTIONS.md)).
- **Web is not completed.** There is no working web build yet. Feel free to pick it up, along with
  anything else in [PROGRESS.md](PROGRESS.md) under *Next* and *Known issues*.

Pull requests, forks and experiments are welcome.

## Features

- **Music**: songs, albums, artists, folders and playlists from your device; search, sort,
  filters, multi-select, queue, duplicate finder, equalizer, sleep timer, playback speed.
- **Radio**: [Radio Browser](https://www.radio-browser.info/) stations with country, language,
  genre and bitrate filters; your own stream URLs (`.pls`/`.m3u` supported); favorites.
- **Radiko** (Japanese radio): live stations for your area, programme guide, timefree replay.
  Needs a Radiko proxy you host yourself (see below).
- **Recording / DVR**: record live radio, schedule shows, save timefree shows after they air.
- **Podcasts**: search and top charts (iTunes Search API), add by RSS URL, OPML import/export,
  episode downloads with pause/resume.
- **Downloads** (Android): paste a YouTube or SoundCloud link, or use *Share → ProjectAudio*.
  Format choice, whole playlists, playlist sync, background downloads with progress
  notifications. Runs [yt-dlp](https://github.com/yt-dlp/yt-dlp) on the device.
- **Files**: browse app folders, music folders and SD cards; move, copy, rename and delete with
  undo; changes stay in sync with the library and queue.

## Build

Requires Flutter (stable, Dart SDK ^3.14) and the Android SDK.

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs   # Drift code generation
flutter analyze
flutter test
flutter build apk --debug
```

Android needs minSdk 24. The APK bundles Python, yt-dlp and ffmpeg, so it is large; use
`flutter build apk --split-per-abi` for smaller per-device APKs.

## Setup after installing

1. **Storage**: on first launch, pick where music, downloads and recordings are saved.
2. **Radiko (optional)**: in *Settings → Radiko proxy*, enter the base URL of your own Radiko proxy
   and its key, then tap *Test connection*. The key is stored in the Android Keystore / iOS
   Keychain. No proxy or key ships with this repository; the default URL is a placeholder.
3. **Downloads**: in *Settings*, tap *Update yt-dlp* once. Sites change often, so update again
   whenever a download says to.
4. **SoundCloud (optional)**: an OAuth token (the same value scdl takes as `--auth-token`) lets
   you download your own likes or private sets.

## Project layout

```
lib/
  core/       constants, services (storage, prefs, secure settings), shared UI
  data/       audio engine, Drift database, API clients, repositories, music scanner
  features/   one folder per tab/feature: music, radio, podcasts, downloads,
              recording, files, player, settings, setup, shell
android/      includes the Kotlin yt-dlp plugin and background-work service
test/         unit and widget tests
```

Riverpod for state, Drift (SQLite) for the database, just_audio + audio_service for playback.
[PROGRESS.md](PROGRESS.md) has the development log and [QUESTIONS.md](QUESTIONS.md) the design
decisions and their alternatives.

## Personal use only (downloads)

YouTube's Terms of Service prohibit downloading content except where YouTube offers a download
option, and SoundCloud's terms restrict downloading tracks the uploader has not made downloadable.
Google Play and the App Store reject apps that download from YouTube. Build and sideload this for
personal use, and only download content you have the rights to.

## Credits

- [yt-dlp](https://github.com/yt-dlp/yt-dlp) (Unlicense), run unmodified through
  [youtubedl-android](https://github.com/yausername/youtubedl-android) (GPL-3.0).
- SoundCloud presets adapted from [scdl](https://github.com/scdl-org/scdl) (GPL-2.0).
- Station data from [Radio Browser](https://www.radio-browser.info/).

## License

[GPL-3.0](LICENSE). The Android build links GPL components, so forks and redistributed builds must
stay under GPL-compatible terms.
