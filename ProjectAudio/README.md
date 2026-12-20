# ProjectAudio

Local-first Flutter audio app for Android and iOS: local music, online radio (Radio Browser +
Radiko through your own proxy), podcasts, radio recording, YouTube/SoundCloud audio downloads and an
audio file manager. Library, playlists, positions, downloads, recordings and settings stay on the
device. There is no backend, no account and no analytics.

Status and next steps: [PROGRESS.md](PROGRESS.md). Open decisions: [QUESTIONS.md](QUESTIONS.md).

## Build

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs   # Drift code generation
flutter analyze
flutter test
flutter build apk --debug
```

Android needs minSdk 24 (youtubedl-android). The debug APK bundles Python, yt-dlp and ffmpeg for
arm64-v8a, armeabi-v7a and x86_64, so it is large; use `flutter build apk --split-per-abi` for
smaller per-device APKs.

To build the Radiko proxy key into the app (it is never in the source), put it in
`secrets.json` next to `pubspec.yaml` (git ignores that file) and pass it at build time:

```bash
# secrets.json: { "RADIKO_PROXY_KEY": "your-key" }
flutter build apk --release --dart-define-from-file=secrets.json
```

Without it the app still builds; enter the key under Settings → Radiko proxy.

## First run

1. **Settings → Radiko proxy**: the base URL defaults to `https://radio.sutekihost.com/v1/radiko`.
   Paste your proxy key, then tap **Test connection** (calls `/health`, then `/area`). The key is
   stored in the Android Keystore / iOS Keychain and is never written into the source tree.
2. **Settings → YouTube & SoundCloud downloads**: tap **Update yt-dlp** once. Extractors break as
   sites change, so update whenever a download reports "update yt-dlp".
3. Optional: a SoundCloud OAuth token (the same value scdl takes as `--auth-token`) for your own
   likes or private sets.

## YouTube and SoundCloud downloads

- Paste a link in **Downloads**, or use **Share → ProjectAudio** from the YouTube or SoundCloud
  app.
- YouTube: Best (original) / M4A / Opus / MP3, an optional specific source stream, and a
  whole-playlist toggle.
- SoundCloud uses scdl's defaults ported to yt-dlp options: AAC/MP3 streams (Opus optional),
  playlist → album tags, "Artist - Title" parsing, an "only new tracks" archive, and profile scopes
  (tracks + reposts, uploads, likes, reposts, playlists).
- SoundCloud Go+ tracks: without a Go+ subscription SoundCloud only serves a 30-second preview.
  Those preview streams are never downloaded. A single Go+ track fails with "SoundCloud Go+ only",
  and in playlists or profiles they are skipped and counted ("3 Go+ tracks skipped"). The info
  card warns before you queue one. A token from a Go+ account (Settings) unlocks full streams.
- Files go to `YouTube/` and `SoundCloud/` in app storage and are added to Local Music
  automatically.
- Android only for now; see QUESTIONS.md for iOS.

### Personal use only

YouTube's Terms of Service prohibit downloading content except where YouTube offers a download
option, and SoundCloud's terms restrict downloading tracks the uploader has not made downloadable.
Google Play and the App Store also reject apps that download from YouTube. This build is meant to
be **sideloaded for personal use**. Only download content you have the rights to.

## Credits

- [yt-dlp](https://github.com/yt-dlp/yt-dlp) (Unlicense). It runs unmodified through
  [youtubedl-android](https://github.com/yausername/youtubedl-android) (GPL-3.0).
- SoundCloud presets adapted from [scdl](https://github.com/scdl-org/scdl) (GPL-2.0).
- Because the Android build links GPL components, distribute it under GPL-compatible terms if you
  share it.
