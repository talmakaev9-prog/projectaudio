//! Radio recording: direct streams written as received (reconnects append),
//! HLS by polling the playlist and appending new segments, Radiko time-free
//! shows saved from the replay. DVR timers are checked by the app.

use std::collections::HashSet;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::audio::source;
use crate::config::{now_ms, safe_name};
use crate::db::Db;
use crate::net;

pub struct Active {
    pub db_id: i64,
    pub station: String,
    pub title: String,
    pub path: Arc<Mutex<PathBuf>>,
    pub stop: Arc<AtomicBool>,
    pub bytes: Arc<AtomicU64>,
    pub started: Instant,
    pub finished: Arc<AtomicBool>,
    pub error: Arc<Mutex<Option<String>>>,
    pub dvr_id: Option<u64>,
}

impl Active {
    pub fn path(&self) -> PathBuf {
        self.path.lock().unwrap().clone()
    }
}

fn sniff_ext(ctype: &str, first: &[u8]) -> &'static str {
    let c = ctype.to_ascii_lowercase();
    if c.contains("aac") || first.starts_with(&[0xff, 0xf1]) || first.starts_with(&[0xff, 0xf9]) {
        "aac"
    } else if c.contains("ogg") || first.starts_with(b"OggS") {
        "ogg"
    } else if c.contains("flac") || first.starts_with(b"fLaC") {
        "flac"
    } else {
        "mp3"
    }
}

/// Starts recording `url`. `until_ms` stops it at a wall-clock time (DVR).
pub fn start(db: &Db, dir: &Path, url: &str, station: &str, title: &str, until_ms: Option<i64>, dvr_id: Option<u64>) -> Active {
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
    let base = if title.is_empty() { station.to_string() } else { format!("{station} - {title}") };
    let path = dir.join(format!("{}_{stamp}.rec", safe_name(&base)));
    let db_id = db.add_recording(station, title, &path.to_string_lossy());
    let a = Active {
        db_id,
        station: station.to_string(),
        title: title.to_string(),
        path: Arc::new(Mutex::new(path)),
        stop: Arc::new(AtomicBool::new(false)),
        bytes: Arc::new(AtomicU64::new(0)),
        started: Instant::now(),
        finished: Arc::new(AtomicBool::new(false)),
        error: Arc::new(Mutex::new(None)),
        dvr_id,
    };
    let (db, url) = (db.clone(), url.to_string());
    let (path, stop, bytes, fin, err) = (a.path.clone(), a.stop.clone(), a.bytes.clone(), a.finished.clone(), a.error.clone());
    std::thread::spawn(move || {
        let r = record(&url, &path, &stop, &bytes, until_ms);
        let final_path = path.lock().unwrap().clone();
        let size = bytes.load(Ordering::SeqCst) as i64;
        let p = final_path.to_string_lossy().to_string();
        match r {
            Ok(()) if size > 0 => db.finish_recording(db_id, &p, size, "done"),
            Ok(()) => db.finish_recording(db_id, &p, 0, "failed"),
            Err(e) => {
                *err.lock().unwrap() = Some(e);
                db.finish_recording(db_id, &p, size, if size > 0 { "done" } else { "failed" });
            }
        }
        if size == 0 {
            let _ = std::fs::remove_file(&final_path);
        }
        fin.store(true, Ordering::SeqCst);
    });
    a
}

/// Gives the `.rec` placeholder its real extension once the format is known.
fn open_file(path: &Arc<Mutex<PathBuf>>, ext: &str) -> Result<std::fs::File, String> {
    let mut p = path.lock().unwrap();
    if p.extension().map(|e| e == "rec").unwrap_or(false) {
        *p = crate::podcasts::unique_path(&p.with_extension(ext));
    }
    std::fs::OpenOptions::new().create(true).append(true).open(&*p).map_err(|e| format!("Can't write the recording: {e}"))
}

fn record(url: &str, path: &Arc<Mutex<PathBuf>>, stop: &AtomicBool, bytes: &AtomicU64, until_ms: Option<i64>) -> Result<(), String> {
    let done = || stop.load(Ordering::SeqCst) || until_ms.map(|u| now_ms() >= u).unwrap_or(false);
    let lower = url.to_ascii_lowercase();
    let is_hls = lower.split('?').next().unwrap_or("").ends_with(".m3u8");
    let mut failures = 0;
    while !done() {
        let r = if is_hls { record_hls(url, path, bytes, &done) } else { record_direct(url, path, bytes, &done) };
        match r {
            Ok(()) => return Ok(()),
            Err(e) => {
                failures += 1;
                if failures > 5 {
                    return Err(e);
                }
                std::thread::sleep(Duration::from_secs(2 * failures));
            }
        }
    }
    Ok(())
}

fn record_direct(url: &str, path: &Arc<Mutex<PathBuf>>, bytes: &AtomicU64, done: &dyn Fn() -> bool) -> Result<(), String> {
    let res = net::stream().get(url).call().map_err(|e| e.to_string())?;
    if res.status().as_u16() >= 400 {
        return Err(format!("The station answered {}", res.status()));
    }
    let ctype = res.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
    if ctype.contains("mpegurl") || ctype.contains("scpls") {
        let text = res.into_body().with_config().limit(1 << 20).read_to_string().map_err(|e| e.to_string())?;
        if text.contains("#EXT-X-") {
            return record_hls(url, path, bytes, done);
        }
        let next = source::first_stream_in_playlist(&text).ok_or("Empty playlist")?;
        return record_direct(&source::join_url(url, &next), path, bytes, done);
    }
    let mut r = res.into_body().into_reader();
    let mut buf = vec![0u8; 32 * 1024];
    let mut file: Option<std::fs::File> = None;
    while !done() {
        let n = r.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("Stream ended".into());
        }
        if file.is_none() {
            file = Some(open_file(path, sniff_ext(&ctype, &buf[..n]))?);
        }
        file.as_mut().unwrap().write_all(&buf[..n]).map_err(|e| e.to_string())?;
        bytes.fetch_add(n as u64, Ordering::Relaxed);
    }
    Ok(())
}

fn record_hls(url: &str, path: &Arc<Mutex<PathBuf>>, bytes: &AtomicU64, done: &dyn Fn() -> bool) -> Result<(), String> {
    let (media, mut pl) = source::resolve_media_playlist(url)?;
    let mut seen: HashSet<u64> = HashSet::new();
    let mut file: Option<std::fs::File> = None;
    // Live: start at the edge, like playback.
    let skip = if pl.ended { 0 } else { pl.segments.len().saturating_sub(3) };
    for s in pl.segments.iter().take(skip) {
        seen.insert(s.seq);
    }
    loop {
        for s in &pl.segments {
            if done() {
                return Ok(());
            }
            if !seen.insert(s.seq) {
                continue;
            }
            let data = source::fetch_segment(&s.url)?;
            if data.is_empty() {
                continue;
            }
            if file.is_none() {
                file = Some(open_file(path, sniff_ext("", &data))?);
            }
            file.as_mut().unwrap().write_all(&data).map_err(|e| e.to_string())?;
            bytes.fetch_add(data.len() as u64, Ordering::Relaxed);
        }
        if pl.ended || done() {
            return Ok(());
        }
        let wait = Instant::now() + Duration::from_secs_f64((pl.target / 2.0).clamp(1.0, 5.0));
        while Instant::now() < wait {
            if done() {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        pl = source::resolve_media_playlist(&media)?.1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sniff() {
        assert_eq!(sniff_ext("audio/aacp", b""), "aac");
        assert_eq!(sniff_ext("", b"OggS...."), "ogg");
        assert_eq!(sniff_ext("audio/mpeg", &[0xff, 0xfb]), "mp3");
    }
}
