# AFK run 2026-12-07 — notes

Setup: no Flutter SDK, no network, project not a git repo. Work happens in a private git copy;
each change is exported as a patch in `patches/`. Nothing in ProjectAudio/ was modified.
Evidence that the code compiled before this run: app-debug.apk built 09:23 after round 7.

## Ideas (status)
1. [built] Finished song/episode keeps last-seconds position → replay / Repeat all starts at the end. Reset on completion; mark episode played.
2. [built] Episode "x min left" (PROGRESS known issue: Episodes.positionMs never updated).
3. [todo] Songs resume mid-song when picked again (positions saved for tracks too). Start tracks at 0 except cold-start restore. DECISION.
4. [idea] Dead files: recordings_tab.dart + placeholder_tab.dart (PROGRESS: "RecordingsTab placeholder is unused"), 4 re-export shims.
5. [idea] _onCompleted can fire twice (pause while completed) → double advance. Unverified.
6. [idea] "Mark as played" doesn't reset the player's saved position.
3. -> [built] songs start at top; ≥20 min files + episodes resume (DECISION)
7. [built] stop() left sleepTimerEndsAt set → stale "Until 23:30"
8. [built] Sleep timer "End of episode/track"; also guards _onCompleted re-fire (idea 5)
9. [built] Podcasts "New" tab across followed shows + refresh all
10. [built] −10/+30 s for episodes/long files; rewind/fastForward overrides
11. [built] Recently played stations in My radio
12. [built] OPML export (share) / import (link, Files action). Android 13+: non-media files in Download/ unreadable without All files access → link import added.
13. [built] Mark played/unplayed resets saved position (idea 6)
