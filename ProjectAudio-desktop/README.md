# ProjectAudio for desktop (Linux and Windows)

A Rust port of the ProjectAudio mobile app: one window for your music library,
internet radio, Radiko, podcasts and YouTube downloads.

## What's in it

- **Music**: scans your storage folder and any extra folders; songs, albums,
  artists, folders and playlists; search, sort, filters; duplicate finder;
  play next / add to queue; tags and covers read from the files.
- **Player**: queue (reorder, shuffle, clear), repeat, playback speed without
  pitch change, sleep timer, resume where you left off, volume and mute,
  10-band equalizer with presets, Max Bass and loudness (per Music / Radio /
  Podcasts or one for everything), media keys (MPRIS on Linux, the media
  overlay on Windows). Shortcuts: Space play/pause, Ctrl+←/→ previous/next.
- **Radio**: Radio Browser search with country, language, genre, format and
  bitrate filters; favourites; your own stations; live song titles (ICY);
  auto-reconnect; recording.
- **Radiko**: stations for your area, what's on now, the 7-day time-free
  guide, timers that record live or time-free programmes.
- **Podcasts**: search, charts by category and region, follow by RSS, OPML
  import/export, episode downloads (pause/resume), played and in-progress
  tracking.
- **Downloads**: YouTube through yt-dlp (installed for you on
  first use), audio format choice, whole playlists with per-item pacing and
  rate-limit retry, playlists kept in sync on a schedule.
- **Files**: browse, rename, new folder, copy, move, delete with undo, folder
  sizes.
- **Recordings**: scheduled timers and saved recordings.

Not carried over from the phone: Android Auto / CarPlay and the lock-screen
player (the desktop uses media keys instead).

## Running the prebuilt binaries

- **Windows**: run `projectaudio.exe`. No installer needed. On first download
  the app fetches yt-dlp and ffmpeg into its data folder.
- **Linux**: `chmod +x projectaudio && ./projectaudio`. Needs glibc 2.39+
  (Ubuntu 24.04, Fedora 40 or newer) and ALSA/PipeWire. For downloads install
  ffmpeg from your package manager (`sudo apt install ffmpeg`). On older
  distros, build from source.

Settings, the library database and caches live in
`~/.local/share/projectaudio` (Linux) or `%APPDATA%\ProjectAudio\data` (Windows).

## Building

Rust 1.85+ (edition 2024).

```sh
# Linux needs: libasound2-dev pkg-config libdbus-1-dev
cargo build --release
```

Cross-compiling Windows from Linux: `rustup target add x86_64-pc-windows-gnu`,
install `mingw-w64`, then `cargo build --release --target x86_64-pc-windows-gnu`.
On Windows itself plain `cargo build --release` works.

### Radiko key

The Radiko proxy key is never in the source. It is read at build time:

```sh
RADIKO_PROXY_KEY=... cargo build --release
```

Without it the app still builds; enter the key under Settings → Radiko.

## Code map

| Path | What |
|---|---|
| `src/audio/` | engine (symphonia decode → resample → time-stretch → EQ → cpal), sources (HTTP, ICY, HLS, MPEG-TS), player/queue |
| `src/db.rs` | SQLite library: tracks, playlists, stations, podcasts, recordings |
| `src/scanner.rs` | folder scan, tags, covers, duplicates |
| `src/radio.rs` | Radio Browser and Radiko clients |
| `src/podcasts.rs` | iTunes search/charts, RSS, OPML, episode downloads |
| `src/downloads.rs` | yt-dlp/ffmpeg install and the download queue |
| `src/recorder.rs` | stream recording |
| `src/ui/` | one file per tab |
