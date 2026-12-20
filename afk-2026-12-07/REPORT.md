# AFK run 2026-12-07: report

Nothing in `ProjectAudio/` was changed. 15 changes, each one patch in `patches/`;
`all-changes.patch` is all of them together and applies cleanly to the tree as it is now.

    cd D:\Programming\ProjectAudio\ProjectAudio
    git apply ..\afk-2026-12-07\all-changes.patch
    # then the gate: pub get, build_runner, analyze, test, build apk

Per-change patches: 0001-0004, 0006, 0007 and 0008 apply alone; the rest build on earlier ones,
so apply them in number order.

UNVERIFIED: there was no Flutter SDK and no network, so none of this has been analyzed,
tested or run. It was checked by reading only. The gate on your PC is the first real check.

## Built
1. Finished songs/episodes start from the beginning next time (bug: replay and Repeat all
   started in the last seconds and skipped on). Finished episodes are marked Played.
2. Started episodes show "12 min left" (PROGRESS known issue: Episodes.positionMs never updated).
3. DECISION: songs start from the top when picked again. Episodes and files of 20 min or more
   (recordings, audiobooks) still resume, and so does the queue restored at app start.
4. The sleep timer is turned off when playback stops (before, it still showed "Until 23:30").
5. Sleep timer option "End of episode" / "End of track". The end of an item now triggers once only.
6. Podcasts "New" tab: unplayed episodes of followed shows, newest first; pull to check all.
7. -10 s / +30 s buttons for episodes and long files; headset/car rewind and fast-forward
   now do these skips (before they did nothing).
8. My radio: "Recently played" (last 8 stations that aren't favorites), with a star.
9. OPML: Podcasts ⋮ exports followed shows (share sheet) and imports from a link; an .opml file
   in Files (Audio files only off) has Import podcasts.
10. Mark as played/unplayed starts the episode over.
11. The sleep timer fades out over its last 10 seconds.
12. Queue sheet: Save as playlist.

13. YouTube downloads always get a cover: the video thumbnail, cropped square, kept as
    `<cache>/youtube-covers/<id>.jpg` and used by the library when the file has none
    (Best/Opus); M4A/MP3 still get it embedded too. Only new downloads; older ones stay bare.
    If downloads start failing at the thumbnail step, the square crop (`--ppa` in
    `YtDlpArgs.squareCoverPpa`) is the first suspect: remove that and it falls back to 16:9.
14. Playlists: one-tap "Add to <last playlist>" in song menus; the picker shows the last-used
    playlist first, song counts and a tick where songs already are, never adds duplicates;
    playlists have Add songs (search + tick several); Now Playing has a Playlist button.
15. Equalizer (Android): Now Playing → EQ, live radio → EQ, Settings → Sound. On/off,
    10 presets, a slider per band, loudness boost. One setting for everything, or separate
    Music / Radio / Podcasts settings that switch with what plays. Bands appear once
    something has played since app start.

New tests (round 2): equalizer_test, YouTube cover lookup, cover args, playlist membership.
New tests: episode_time_left_test, opml_test, opml_import_test, and 4 repository tests.
