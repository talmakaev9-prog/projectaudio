//! Music library scanning (incremental, tags and covers parsed on worker
//! threads) and duplicate detection.

use lofty::prelude::*;
use sha1::{Digest, Sha1};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use crate::config::{cache_dir, is_audio_file};
use crate::db::{Db, Track};

#[derive(Default)]
pub struct ScanProgress {
    pub found: AtomicUsize,
    pub parsed: AtomicUsize,
}

fn hidden(e: &walkdir::DirEntry) -> bool {
    e.depth() > 0 && e.file_name().to_str().map(|s| s.starts_with('.')).unwrap_or(false)
}

fn stamp(p: &Path) -> Option<(i64, i64)> {
    let m = std::fs::metadata(p).ok()?;
    let mt = m.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_millis() as i64;
    Some((m.len() as i64, mt))
}

/// Walks `folders`, parses new or changed files and drops rows for files
/// that are gone. Returns (added or updated, removed).
pub fn scan(db: &Db, folders: &[PathBuf], progress: &ScanProgress) -> (usize, usize) {
    let known = db.track_stamps();
    let mut seen: HashSet<String> = HashSet::new();
    let mut todo: Vec<(PathBuf, (i64, i64))> = vec![];
    for f in folders {
        for e in walkdir::WalkDir::new(f).follow_links(true).into_iter().filter_entry(|e| !hidden(e)).flatten() {
            if !e.file_type().is_file() || !is_audio_file(e.path()) {
                continue;
            }
            let p = e.path().to_string_lossy().to_string();
            progress.found.fetch_add(1, Ordering::Relaxed);
            if !seen.insert(p.clone()) {
                continue;
            }
            if let Some(st) = stamp(e.path()) {
                if known.get(&p) != Some(&st) {
                    todo.push((e.path().to_path_buf(), st));
                }
            }
        }
    }
    let parsed = parse_many(&todo, progress);
    let n = parsed.len();
    for chunk in parsed.chunks(500) {
        db.upsert_tracks(chunk);
    }
    // Only prune inside the folders we scanned (and folders that vanished).
    let gone: Vec<String> = known.keys().filter(|p| !seen.contains(*p) && (folders.iter().any(|f| Path::new(p).starts_with(f)) || !Path::new(p).exists())).cloned().collect();
    db.delete_tracks(&gone);
    (n, gone.len())
}

/// Indexes just these files (after a download), never a full scan.
pub fn index_files(db: &Db, paths: &[PathBuf]) {
    let todo: Vec<_> = paths.iter().filter(|p| is_audio_file(p)).filter_map(|p| stamp(p).map(|s| (p.clone(), s))).collect();
    let parsed = parse_many(&todo, &ScanProgress::default());
    db.upsert_tracks(&parsed);
}

fn parse_many(todo: &[(PathBuf, (i64, i64))], progress: &ScanProgress) -> Vec<Track> {
    let threads = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4).clamp(2, 8);
    let chunk = todo.len().div_ceil(threads).max(1);
    let out = Arc::new(std::sync::Mutex::new(Vec::with_capacity(todo.len())));
    std::thread::scope(|s| {
        for part in todo.chunks(chunk) {
            let out = out.clone();
            s.spawn(move || {
                let mut v = Vec::with_capacity(part.len());
                for (p, st) in part {
                    v.push(parse_file(p, *st));
                    progress.parsed.fetch_add(1, Ordering::Relaxed);
                }
                out.lock().unwrap().extend(v);
            });
        }
    });
    Arc::try_unwrap(out).map(|m| m.into_inner().unwrap()).unwrap_or_default()
}

pub fn youtube_id(path: &str) -> Option<String> {
    let stem = Path::new(path).file_stem()?.to_string_lossy().to_string();
    let open = stem.rfind('[')?;
    let id = stem[open + 1..].strip_suffix(']')?;
    (id.len() == 11 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')).then(|| id.to_string())
}

pub fn covers_dir() -> PathBuf {
    let d = cache_dir().join("covers");
    let _ = std::fs::create_dir_all(&d);
    d
}

pub fn youtube_covers_dir() -> PathBuf {
    let d = cache_dir().join("youtube-covers");
    let _ = std::fs::create_dir_all(&d);
    d
}

pub fn parse_file(p: &Path, (size, modified): (i64, i64)) -> Track {
    let path = p.to_string_lossy().to_string();
    let mut t = Track { path: path.clone(), size, modified_ms: modified, ..Default::default() };
    if let Ok(f) = lofty::read_from_path(p) {
        t.duration_ms = Some(f.properties().duration().as_millis() as i64).filter(|d| *d > 0);
        if let Some(tag) = f.primary_tag().or_else(|| f.first_tag()) {
            t.title = tag.title().map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            t.artist = tag.artist().map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            t.album = tag.album().map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            t.genre = tag.genre().map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
            t.track_no = tag.track().map(|n| n as i64);
            t.year = tag.date().map(|d| d.year as i64);
            if let Some(pic) = tag.pictures().first() {
                let data = pic.data();
                let hash = Sha1::digest(data);
                let name: String = hash.iter().take(10).map(|b| format!("{b:02x}")).collect();
                let cp = covers_dir().join(format!("{name}.img"));
                if cp.exists() || std::fs::write(&cp, data).is_ok() {
                    t.cover = Some(cp.to_string_lossy().to_string());
                }
            }
        }
    }
    if t.cover.is_none() {
        if let Some(id) = youtube_id(&path) {
            let c = youtube_covers_dir().join(format!("{id}.jpg"));
            if c.exists() {
                t.cover = Some(c.to_string_lossy().to_string());
            }
        }
    }
    if t.cover.is_none() {
        if let Some(dir) = p.parent() {
            for n in ["cover.jpg", "folder.jpg", "cover.png", "Cover.jpg", "Folder.jpg", "front.jpg"] {
                let c = dir.join(n);
                if c.exists() {
                    t.cover = Some(c.to_string_lossy().to_string());
                    break;
                }
            }
        }
    }
    t
}

// --------------------------------------------------------------- duplicates

#[derive(Clone, Debug)]
pub struct DupGroup {
    pub reason: String,
    /// First is the copy we suggest keeping.
    pub tracks: Vec<Track>,
}

fn clean_title(t: &Track) -> String {
    let re = regex::Regex::new(r"(?i)\s*[\(\[][^\)\]]*(official|video|audio|lyrics?|hd|hq|remaster(ed)?|visualizer|\d{4})[^\)\]]*[\)\]]|\s*\[[A-Za-z0-9_-]{11}\]$|\s*\(\d+\)$").unwrap();
    let s = re.replace_all(&t.display_title(), "").to_lowercase();
    s.chars().filter(|c| c.is_alphanumeric() || c.is_whitespace()).collect::<String>().split_whitespace().collect::<Vec<_>>().join(" ")
}

fn keep_score(t: &Track) -> (i64, i64, i64, i64) {
    let copy = regex::Regex::new(r"\(\d+\)\.[^.]+$").unwrap().is_match(&t.path);
    (if copy { 0 } else { 1 }, t.size, t.play_count, -t.added_ms)
}

/// Identical files, same YouTube video, or same title+artist with length within 3 s.
pub fn find_duplicates(tracks: &[Track]) -> Vec<DupGroup> {
    let mut groups: Vec<(String, Vec<usize>)> = vec![];
    // Identical files: same size, then same SHA-1.
    let mut by_size: HashMap<i64, Vec<usize>> = HashMap::new();
    for (i, t) in tracks.iter().enumerate() {
        if t.size > 0 {
            by_size.entry(t.size).or_default().push(i);
        }
    }
    for idx in by_size.values().filter(|v| v.len() > 1) {
        let mut by_hash: HashMap<Vec<u8>, Vec<usize>> = HashMap::new();
        for &i in idx {
            if let Ok(d) = std::fs::read(&tracks[i].path) {
                by_hash.entry(Sha1::digest(&d).to_vec()).or_default().push(i);
            }
        }
        groups.extend(by_hash.into_values().filter(|v| v.len() > 1).map(|v| ("Identical files".to_string(), v)));
    }
    let mut by_id: HashMap<String, Vec<usize>> = HashMap::new();
    for (i, t) in tracks.iter().enumerate() {
        if let Some(id) = youtube_id(&t.path) {
            by_id.entry(id).or_default().push(i);
        }
    }
    groups.extend(by_id.into_values().filter(|v| v.len() > 1).map(|v| ("Same YouTube video".to_string(), v)));
    let mut by_title: HashMap<(String, String), Vec<usize>> = HashMap::new();
    for (i, t) in tracks.iter().enumerate() {
        let ct = clean_title(t);
        if !ct.is_empty() {
            by_title.entry((ct, t.display_artist().to_lowercase())).or_default().push(i);
        }
    }
    for v in by_title.into_values().filter(|v| v.len() > 1) {
        // Split into clusters whose lengths are within 3 s.
        let mut v = v;
        v.sort_by_key(|&i| tracks[i].duration_ms.unwrap_or(0));
        let mut cur: Vec<usize> = vec![];
        for i in v {
            if let Some(&last) = cur.last() {
                if (tracks[i].duration_ms.unwrap_or(0) - tracks[last].duration_ms.unwrap_or(0)).abs() > 3000 {
                    if cur.len() > 1 {
                        groups.push(("Same title and artist".into(), cur.clone()));
                    }
                    cur.clear();
                }
            }
            cur.push(i);
        }
        if cur.len() > 1 {
            groups.push(("Same title and artist".into(), cur));
        }
    }
    // Merge overlapping groups.
    let mut merged: Vec<(String, HashSet<usize>)> = vec![];
    for (reason, g) in groups {
        let set: HashSet<usize> = g.into_iter().collect();
        if let Some(m) = merged.iter_mut().find(|(_, s)| !s.is_disjoint(&set)) {
            m.1.extend(set);
        } else {
            merged.push((reason, set));
        }
    }
    merged
        .into_iter()
        .map(|(reason, set)| {
            let mut ts: Vec<Track> = set.into_iter().map(|i| tracks[i].clone()).collect();
            ts.sort_by_key(|t| std::cmp::Reverse(keep_score(t)));
            DupGroup { reason, tracks: ts }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn yt_ids() {
        assert_eq!(youtube_id("/m/Song [dQw4w9WgXcQ].m4a").as_deref(), Some("dQw4w9WgXcQ"));
        assert_eq!(youtube_id("/m/Song [live].m4a"), None);
    }

    #[test]
    fn dup_by_title() {
        let a = Track { path: "/a/Song (Official Video).mp3".into(), artist: Some("X".into()), duration_ms: Some(200_000), size: 1, ..Default::default() };
        let b = Track { path: "/b/Song.mp3".into(), artist: Some("X".into()), duration_ms: Some(201_000), size: 2, ..Default::default() };
        let c = Track { path: "/c/Song.mp3".into(), artist: Some("X".into()), duration_ms: Some(300_000), size: 3, ..Default::default() };
        let g = find_duplicates(&[a, b, c]);
        assert_eq!(g.len(), 1);
        assert_eq!(g[0].tracks.len(), 2);
        assert_eq!(g[0].tracks[0].path, "/b/Song.mp3");
    }
}
