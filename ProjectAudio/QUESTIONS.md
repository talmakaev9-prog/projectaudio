# QUESTIONS — decisions taken with a default (change any of them)

1. **scdl integration approach** — Default: *port, don't embed*. scdl 3.x is a wrapper around
   yt-dlp (it builds yt-dlp options and adds a few Python post-processors). On Android the bundled
   yt-dlp from youtubedl-android already has the SoundCloud extractors, so scdl's defaults are
   ported to Dart (`lib/features/downloads/domain/ytdlp_args.dart`) and run on the same engine as
   YouTube. Alternative: embed CPython via Chaquopy and run scdl unchanged (bigger APK, new
   non-approved dependency, scdl's own deps `soundcloud-v2`, `mutagen`, `docopt-ng`).

2. **Which yt-dlp build** — Default: the one bundled in youtubedl-android 0.18.1, updated in-app
   with "Update yt-dlp" (stable channel). The local `yt-dlp-master` checkout (2026.12.06) is used
   as a reference only; its source is not modified or bundled. Alternative: package that checkout
   as the engine zip (needs a build step with `make yt-dlp` and a custom install path).

3. **iOS downloader** — Default: feature disabled on iOS (`UnsupportedDownloader`, Downloads tab
   explains it). Options: embedded Python (BeeWare / Python-Apple-support) — not App Store-safe for
   this use; or a self-hosted yt-dlp service (conflicts with "no backend").

4. **New dependency `flutter_secure_storage: ^10.3.1`** — pre-approved; added for the Radiko key
   and SoundCloud token.

5. **youtubedl-android 0.18.1** — pre-approved by the spec ("latest version"); 0.18.1 is the
   version on the project README at the time of writing. Bump if Maven Central has newer.

6. **SoundCloud existing files** — scdl's default `--break-on-existing` (stop the whole run at the
   first existing file) is not used; the app skips existing files and, with "Only new tracks"
   (default on), uses a download archive at `SoundCloud/.scdl-archive.txt`.

7. **Output location** — `YouTube/` and `SoundCloud/` live in app storage (visible in the File
   Manager and auto-indexed). Exporting to public `Music/` via MediaStore/SAF comes with M7.

8. **Removed `just_audio_background`** — it is not pre-approved and conflicts with the custom
   `audio_service` handler the spec asks for.

9. **Built-in Radiko key** — The spec says nothing is hard-coded, but the owner asked for the key
   to be built in (2026-12-06). Default: `AppConstants.radikoDefaultProxyKey` (set at build time with
   `--dart-define=RADIKO_PROXY_KEY=...`, so it is not in the source) is used whenever no
   key is saved in Settings; a saved key overrides it. Note the key is readable by anyone who
   unpacks the APK — rotate it on the proxy if the APK is shared.

10. **Cleartext (http) streams** — Default: keep `usesCleartextTraffic=false` (spec: HTTPS only);
    Radio Browser results are filtered with `is_https=true`, http feeds/enclosures are tried as
    https. Many stations only stream over http; allowing them needs a network-security-config
    exception for audio streams.

11. **Podcast search source** — RSS.com has no public, keyless search API. Default: Apple's iTunes
    Search API (no key, returns the RSS feed URL). The service class is isolated so an RSS.com
    client can replace it if an API key becomes available.

12. **Downloads tab removed from the bottom bar** — owner request (2026-12-06). The downloader is
    a page reachable from Music, Files, Settings and Share → ProjectAudio.

13. **Folder picking without SAF** — no SAF/file-picker dependency is approved (the unused
    `file_picker` was removed because it broke the build). Default: Music/Download/Podcasts are
    added automatically after the audio permission is granted, and other folders by typing a path.

14. **Storage folder** — Default suggestion `Music/ProjectAudio` (Android allows apps to create
    audio files there and in `Download/` without extra permissions). yt-dlp itself works in
    private staging and only finished audio is moved, because MediaStore rejects `.part`/`.jpg`
    files inside `Music/`. Changing the folder later does not move existing files.

15. **YouTube playlists one video per run** — Default: yes, for reliable per-video progress,
    errors and cancel. Cost: Python start-up per video (~1–2 s). SoundCloud sets still use one
    run (scdl semantics, download archive) with line-parsed telemetry.

16. **Recording without a dedicated foreground service** — Superseded (round 5): downloads and
    recordings share `BackgroundWorkService` (foreground service type dataSync).

17. **SD cards** — Reading/scanning music on SD cards works with the audio permission. Saving
    there needs either "All files access" (MANAGE_EXTERNAL_STORAGE, asked only when an SD-card or
    non-Music/Download folder is chosen; fine for a sideloaded app, but Google Play restricts it)
    or the app's own folder on the card (`Android/data/<app>/files/ProjectAudio`, deleted on
    uninstall). Default: the user chooses in a dialog. No SAF dependency is used.

18. **Battery whitelist** — `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` is used to show Android's
    "always run in background" dialog. Fine for sideloading; Google Play only allows it for some
    app types. Some OEMs (Samsung "sleeping apps", Xiaomi autostart) need an extra manual step;
    the Settings tile's long-press opens the system list.

19. **Audio fingerprint duplicates** — needs Chromaprint (native) or a fingerprint service; not
    pre-approved. Default: hash + YouTube id + cleaned metadata/length matching.

20. **DVR for Radiko via timefree** — Default: scheduled Radiko shows on timefree stations are
    saved from the replay after they air (reliable without keeping the app alive). Live timers
    for other stations require the app running; an AlarmManager wake-up would need more native
    code.


21. **New dependency `share_plus: ^13.3.1`** (2026-12-07) — the owner asked for sharing. It
    opens the system share sheet on Android / iOS and handles file sharing (FileProvider) itself.
    Where it is unavailable, text and links go to the clipboard instead. Alternative: a small
    Kotlin `ACTION_SEND` channel plus a FileProvider (Android only, more native code).

22. **Podcast discovery source** — Default: Apple's keyless endpoints (charts from
    `rss.marketingtools.apple.com`, details and latest episodes from `itunes.apple.com/lookup`,
    categories via iTunes Search). Chart region = device region. Alternative: Podcast Index
    (needs an API key + secret).

23. **Undo for deletes** — Default: a hidden `.pa-trash/<timestamp>/` folder beside the
    files and a 6-second Undo snackbar, then a real delete. No system trash is used
    (MediaStore trash needs Android 11+ and a SAF/MediaStore dependency).

24. **Radio Next / Previous** — Default: the station list you played from is the queue and it
    wraps around; unreachable stations are skipped automatically. Alternative: stop at the end
    of the list.
