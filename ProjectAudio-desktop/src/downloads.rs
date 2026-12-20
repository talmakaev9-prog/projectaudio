//! YouTube audio downloads with yt-dlp (a separate process).
//! The app installs and updates yt-dlp (and ffmpeg on Windows) itself.
//! Arguments follow the mobile app's YtDlpArgs.

use regex::Regex;
use serde_json::Value;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, LazyLock, Mutex};
use std::time::{Duration, Instant};

use crate::config::{data_dir, safe_name};
use crate::db::Db;

pub fn tools_dir() -> PathBuf {
    let d = data_dir().join("tools");
    let _ = std::fs::create_dir_all(&d);
    d
}

const EXE: &str = if cfg!(windows) { ".exe" } else { "" };

/// yt-dlp: our copy first, then PATH.
pub fn ytdlp_path() -> Option<PathBuf> {
    let own = tools_dir().join(format!("yt-dlp{EXE}"));
    if own.exists() {
        return Some(own);
    }
    which(&format!("yt-dlp{EXE}"))
}

pub fn ffmpeg_dir() -> Option<PathBuf> {
    let own = tools_dir();
    if own.join(format!("ffmpeg{EXE}")).exists() {
        return Some(own);
    }
    which(&format!("ffmpeg{EXE}")).and_then(|p| p.parent().map(Path::to_path_buf))
}

/// Deno: YouTube needs a JavaScript runtime for yt-dlp (since yt-dlp 2025.11).
pub fn deno_path() -> Option<PathBuf> {
    let own = tools_dir().join(format!("deno{EXE}"));
    if own.exists() {
        return Some(own);
    }
    which(&format!("deno{EXE}"))
}

/// Downloads Deno from GitHub into the tools folder.
pub fn install_deno() -> Result<(), String> {
    let target = if cfg!(windows) {
        "x86_64-pc-windows-msvc"
    } else if cfg!(target_arch = "aarch64") {
        "aarch64-unknown-linux-gnu"
    } else {
        "x86_64-unknown-linux-gnu"
    };
    let zip_path = tools_dir().join("deno.zip");
    download_file(&format!("https://github.com/denoland/deno/releases/latest/download/deno-{target}.zip"), &zip_path)?;
    let f = std::fs::File::open(&zip_path).map_err(|e| e.to_string())?;
    let mut z = zip::ZipArchive::new(f).map_err(|e| e.to_string())?;
    let mut entry = z.by_name(&format!("deno{EXE}")).map_err(|e| e.to_string())?;
    let to = tools_dir().join(format!("deno{EXE}"));
    let tmp = to.with_extension("part");
    let mut out = std::fs::File::create(&tmp).map_err(|e| e.to_string())?;
    std::io::copy(&mut entry, &mut out).map_err(|e| e.to_string())?;
    drop(out);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755));
    }
    std::fs::rename(&tmp, &to).map_err(|e| e.to_string())?;
    drop(entry);
    drop(z);
    let _ = std::fs::remove_file(zip_path);
    Ok(())
}

static DENO_INSTALL: Mutex<()> = Mutex::new(());

/// Installs Deno once if it's missing; several download threads may ask at the same time.
pub fn ensure_deno() -> Result<(), String> {
    let _g = DENO_INSTALL.lock().unwrap();
    if deno_path().is_some() {
        return Ok(());
    }
    install_deno().map_err(|e| format!("Couldn't get Deno, which YouTube downloads need: {e}"))
}

fn js_args() -> Vec<String> {
    deno_path().map(|d| vec!["--js-runtimes".into(), format!("deno:{}", d.to_string_lossy())]).unwrap_or_default()
}

fn which(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH").and_then(|paths| std::env::split_paths(&paths).map(|p| p.join(name)).find(|p| p.is_file()))
}

pub fn command(exe: &Path) -> Command {
    let mut c = Command::new(exe);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // CREATE_NO_WINDOW | BELOW_NORMAL_PRIORITY_CLASS: downloads (and the ffmpeg/deno they start) yield to playback.
        c.creation_flags(0x0800_0000 | 0x0000_4000);
    }
    c.stdin(Stdio::null());
    // Windows Python otherwise writes the ANSI code page, which isn't valid UTF-8 for many titles.
    c.env("PYTHONIOENCODING", "utf-8").env("PYTHONUTF8", "1");
    c
}

fn download_file(url: &str, to: &Path) -> Result<(), String> {
    let res = crate::net::stream().get(url).call().map_err(|e| e.to_string())?;
    if res.status().as_u16() >= 400 {
        return Err(format!("GitHub answered {}", res.status()));
    }
    let tmp = to.with_extension("download");
    let mut f = std::fs::File::create(&tmp).map_err(|e| e.to_string())?;
    std::io::copy(&mut res.into_body().into_reader(), &mut f).map_err(|e| e.to_string())?;
    drop(f);
    std::fs::rename(&tmp, to).map_err(|e| e.to_string())
}

/// Downloads the latest standalone yt-dlp from GitHub.
pub fn install_ytdlp() -> Result<String, String> {
    let asset = if cfg!(windows) {
        "yt-dlp.exe"
    } else if cfg!(target_arch = "aarch64") {
        "yt-dlp_linux_aarch64"
    } else {
        "yt-dlp_linux"
    };
    let to = tools_dir().join(format!("yt-dlp{EXE}"));
    download_file(&format!("https://github.com/yt-dlp/yt-dlp/releases/latest/download/{asset}"), &to)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&to, std::fs::Permissions::from_mode(0o755));
    }
    version()
}

/// Windows: ffmpeg + ffprobe from yt-dlp's FFmpeg builds.
pub fn install_ffmpeg() -> Result<(), String> {
    if !cfg!(windows) {
        return Err("Install ffmpeg with your package manager (for example: sudo apt install ffmpeg).".into());
    }
    let zip_path = tools_dir().join("ffmpeg.zip");
    download_file("https://github.com/yt-dlp/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip", &zip_path)?;
    let f = std::fs::File::open(&zip_path).map_err(|e| e.to_string())?;
    let mut z = zip::ZipArchive::new(f).map_err(|e| e.to_string())?;
    for i in 0..z.len() {
        let mut entry = z.by_index(i).map_err(|e| e.to_string())?;
        let name = entry.name().to_string();
        for want in ["ffmpeg.exe", "ffprobe.exe"] {
            if name.ends_with(&format!("/bin/{want}")) {
                let mut out = std::fs::File::create(tools_dir().join(want)).map_err(|e| e.to_string())?;
                std::io::copy(&mut entry, &mut out).map_err(|e| e.to_string())?;
            }
        }
    }
    let _ = std::fs::remove_file(zip_path);
    Ok(())
}

pub fn version() -> Result<String, String> {
    let exe = ytdlp_path().ok_or("yt-dlp isn't installed yet")?;
    let out = command(&exe).arg("--version").output().map_err(|e| e.to_string())?;
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

pub fn update_ytdlp() -> Result<String, String> {
    let exe = ytdlp_path().ok_or("yt-dlp isn't installed yet")?;
    if !exe.starts_with(tools_dir()) {
        return Err("yt-dlp comes from your system; update it with your package manager, or install the app's own copy.".into());
    }
    let out = command(&exe).arg("-U").output().map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&out.stdout).to_string() + &String::from_utf8_lossy(&out.stderr);
    if !out.status.success() {
        // Self-update can fail (permissions, older builds): download it fresh.
        return install_ytdlp();
    }
    Ok(text.lines().last().unwrap_or("").to_string())
}

// -------------------------------------------------------------------- model

#[derive(Clone, Debug, PartialEq)]
pub struct AudioFormat {
    pub id: String,
    pub label: String,
}

#[derive(Clone, Debug, Default)]
pub struct MediaInfo {
    pub url: String,
    pub title: String,
    pub uploader: String,
    pub duration: Option<f64>,
    pub thumbnail: String,
    pub is_playlist: bool,
    pub entries: Vec<(String, String)>,
    pub entry_count: usize,
    pub formats: Vec<AudioFormat>,
}

pub fn parse_info(url: &str, v: &Value) -> MediaInfo {
    let s = |v: &Value, k: &str| v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string();
    let entries: Vec<(String, String)> = v
        .get("entries")
        .and_then(|e| e.as_array())
        .map(|a| a.iter().map(|e| (s(e, "id"), s(e, "title"))).collect())
        .unwrap_or_default();
    let mut formats: Vec<AudioFormat> = v
        .get("formats")
        .and_then(|f| f.as_array())
        .map(|a| {
            a.iter()
                .filter(|f| s(f, "vcodec") == "none" || f.get("vcodec").is_none())
                .filter(|f| s(f, "acodec") != "none")
                .map(|f| {
                    let abr = f.get("abr").and_then(|x| x.as_f64()).map(|b| format!(" · {b:.0} kbps")).unwrap_or_default();
                    AudioFormat { id: s(f, "format_id"), label: format!("{} · {}{abr}", s(f, "ext"), s(f, "acodec")) }
                })
                .collect()
        })
        .unwrap_or_default();
    formats.reverse();
    MediaInfo {
        url: url.to_string(),
        title: s(v, "title"),
        uploader: { let u = s(v, "uploader"); if u.is_empty() { s(v, "channel") } else { u } },
        duration: v.get("duration").and_then(|d| d.as_f64()),
        thumbnail: s(v, "thumbnail"),
        is_playlist: s(v, "_type") == "playlist" || !entries.is_empty(),
        entry_count: v.get("playlist_count").and_then(|c| c.as_u64()).map(|c| c as usize).unwrap_or(entries.len()),
        entries,
        formats,
    }
}

fn run_json(args: &[String]) -> Result<Value, String> {
    let exe = ytdlp_path().ok_or("yt-dlp isn't installed. Go to Settings → Downloads → Install yt-dlp.")?;
    let out = command(&exe).args(js_args()).args(args).stdout(Stdio::piped()).stderr(Stdio::piped()).output().map_err(|e| e.to_string())?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).to_string();
        return Err(friendly_error(&err));
    }
    serde_json::from_slice(&out.stdout).map_err(|e| format!("yt-dlp gave an unreadable answer: {e}"))
}

pub fn fetch_info(url: &str) -> Result<MediaInfo, String> {
    let a: Vec<String> = ["--dump-single-json", "--flat-playlist", "--playlist-end", "100", "--no-warnings", url].iter().map(|s| s.to_string()).collect();
    Ok(parse_info(url, &run_json(&a)?))
}

fn list_playlist(url: &str) -> Result<MediaInfo, String> {
    let a: Vec<String> = ["--dump-single-json", "--flat-playlist", "--yes-playlist", "--no-warnings", url].iter().map(|s| s.to_string()).collect();
    Ok(parse_info(url, &run_json(&a)?))
}

const SQUARE_COVER_PPA: &str = "ThumbnailsConvertor+ffmpeg_o:-c:v mjpeg -qmin 1 -qscale:v 1 -vf crop=\"'if(gt(ih,iw),iw,ih)':'if(gt(iw,ih),ih,iw)'\"";

pub struct ArgCtx {
    pub print_file: PathBuf,
    pub ffmpeg: Option<PathBuf>,
    pub rate_limit: String,
}

fn common(ctx: &ArgCtx) -> Vec<String> {
    let mut a: Vec<String> = [
        "--newline", "--no-mtime", "--windows-filenames", "--trim-filenames", "200", "--output-na-placeholder", "", "--no-overwrites",
        "--retries", "3", "--fragment-retries", "3", "--print-to-file", "after_move:filepath",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    a.push(ctx.print_file.to_string_lossy().to_string());
    a.extend(js_args());
    match ctx.rate_limit.as_str() {
        "none" => {}
        "" => a.extend(["--limit-rate".into(), "2M".into()]),
        r => a.extend(["--limit-rate".into(), r.into()]),
    }
    if let Some(f) = &ctx.ffmpeg {
        a.extend(["--ffmpeg-location".into(), f.to_string_lossy().to_string()]);
    }
    a
}

/// best | m4a | opus | mp3
pub fn youtube_args(ctx: &ArgCtx, out_dir: &Path, format: &str, format_id: Option<&str>, whole_playlist: bool, folder: Option<&str>) -> Vec<String> {
    let has_ff = ctx.ffmpeg.is_some();
    let selector = format_id.map(str::to_string).unwrap_or_else(|| {
        match (format, has_ff) {
            ("opus", true) => "bestaudio[acodec=opus]/bestaudio/best",
            ("m4a", _) | (_, false) => "bestaudio[ext=m4a]/bestaudio/best",
            _ => "bestaudio/best",
        }
        .into()
    });
    let mut a = common(ctx);
    let dir = match folder {
        Some(f) => format!("{}/{}", out_dir.to_string_lossy(), safe_name(f)),
        None => format!("{}/%(playlist|)s", out_dir.to_string_lossy()),
    };
    a.extend(["-o".into(), format!("{dir}/%(title)s [%(id)s].%(ext)s"), "-f".into(), selector]);
    if has_ff {
        a.push("-x".into());
        match format {
            "m4a" => a.extend(["--audio-format".into(), "m4a".into()]),
            "opus" => a.extend(["--audio-format".into(), "opus".into()]),
            "mp3" => a.extend(["--audio-format".into(), "mp3".into(), "--audio-quality".into(), "0".into()]),
            _ => {}
        }
        a.push("--embed-metadata".into());
        let covers = crate::scanner::youtube_covers_dir();
        a.extend(["--write-thumbnail".into(), "-o".into(), format!("thumbnail:{}/%(id)s.%(ext)s", covers.to_string_lossy())]);
        a.extend(["--convert-thumbnails".into(), "jpg".into(), "--ppa".into(), SQUARE_COVER_PPA.into()]);
        if format == "m4a" || format == "mp3" {
            a.push("--embed-thumbnail".into());
        }
    }
    a.push(if whole_playlist { "--yes-playlist".into() } else { "--no-playlist".into() });
    a
}

// ------------------------------------------------------------ output lines

static PROGRESS_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^\[download\]\s+(\d+(?:\.\d+)?)%(?:\s+of\s+~?\s*(\S+))?(?:\s+in\s+\S+)?(?:\s+at\s+(\S+))?(?:\s+ETA\s+(\S+))?").unwrap());
static ITEM_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^\[download\]\s+Downloading (?:item|video)\s+(\d+)\s+of\s+(\d+)").unwrap());

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ProgressLine {
    pub percent: f32,
    pub size: Option<String>,
    pub speed: Option<String>,
    pub eta: Option<String>,
}

pub fn parse_progress(line: &str) -> Option<ProgressLine> {
    let m = PROGRESS_RE.captures(line.trim())?;
    let speed = m.get(3).map(|s| s.as_str().to_string()).filter(|s| !s.starts_with("Unknown"));
    let eta = m.get(4).map(|s| s.as_str().to_string()).filter(|s| !s.starts_with("Unknown"));
    Some(ProgressLine { percent: m[1].parse::<f32>().ok()?.clamp(0.0, 100.0), size: m.get(2).map(|s| s.as_str().to_string()), speed, eta })
}

pub fn item_counter(line: &str) -> Option<(usize, usize)> {
    let m = ITEM_RE.captures(line.trim())?;
    Some((m[1].parse().ok()?, m[2].parse().ok()?))
}

pub fn stage(line: &str) -> Option<&'static str> {
    let t = line.trim();
    if t.starts_with("[download] Downloading playlist") {
        return Some("Reading playlist…");
    }
    if t.contains("has already been recorded in the archive") || t.contains("has already been downloaded") {
        return Some("Already downloaded, skipped");
    }
    if t.starts_with("[download]") {
        return Some("Downloading");
    }
    if ["[ExtractAudio]", "[VideoRemuxer]", "[VideoConvertor]", "[FixupM4a]", "[Merger]"].iter().any(|p| t.starts_with(p)) {
        return Some("Converting");
    }
    if ["[Metadata]", "[EmbedThumbnail]", "[ThumbnailsConvertor]"].iter().any(|p| t.starts_with(p)) {
        return Some("Adding tags and cover");
    }
    if t.starts_with("[youtube") {
        return Some("Fetching info");
    }
    None
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrKind {
    Private,
    Geo,
    Unsupported,
    Login,
    Unavailable,
    Outdated,
    RateLimited,
    Network,
    Unknown,
}

pub fn classify(text: &str) -> ErrKind {
    let t = text.to_lowercase();
    let has = |s: &str| t.contains(s);
    if has("http error 429") || has("too many requests") || has("not a bot") {
        return ErrKind::RateLimited;
    }
    if has("private video") || has("video is private") || has("this track is private") || has("playlist is private") {
        return ErrKind::Private;
    }
    if has("not available in your country") || has("geo restrict") || has("geo-restrict") || has("blocked it in your country") {
        return ErrKind::Geo;
    }
    if has("unsupported url") {
        return ErrKind::Unsupported;
    }
    if has("sign in to confirm your age") || has("login required") || has("requires authentication") || has("use --cookies") || has("oauth token") {
        return ErrKind::Login;
    }
    if has("video unavailable") || has("is not available") || has("has been removed") || has("http error 404") || has("does not exist") {
        return ErrKind::Unavailable;
    }
    if has("unable to extract") || has("nsig extraction failed") || has("please report this issue") || has("update to the latest version") || has("signature extraction failed") {
        return ErrKind::Outdated;
    }
    if has("timed out") || has("timeout") || has("connection reset") || has("network is unreachable") || has("name resolution") || has("getaddrinfo") || has("unable to download webpage") || has("ssl") {
        return ErrKind::Network;
    }
    ErrKind::Unknown
}

pub fn last_error_line(stderr: &str) -> String {
    let lines: Vec<&str> = stderr.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    lines.iter().rev().find(|l| l.starts_with("ERROR:")).or(lines.last()).map(|s| s.to_string()).unwrap_or_default()
}

pub fn friendly_error(stderr: &str) -> String {
    let line = last_error_line(stderr);
    let msg = match classify(stderr) {
        ErrKind::Private => "This is private.",
        ErrKind::Geo => "Not available in your country.",
        ErrKind::Unsupported => "This link isn't supported.",
        ErrKind::Login => "This needs a login (age-restricted or members-only).",
        ErrKind::Unavailable => "This is unavailable or was removed.",
        ErrKind::Outdated => "The site changed: update yt-dlp in Settings and try again.",
        ErrKind::RateLimited => "The site is rate-limiting downloads. Wait a while and retry.",
        ErrKind::Network => "Network problem. Check your connection and retry.",
        ErrKind::Unknown => return if line.is_empty() { "yt-dlp failed".into() } else { line },
    };
    if line.is_empty() { msg.to_string() } else { format!("{msg} ({line})") }
}

// --------------------------------------------------------------------- jobs

#[derive(Clone, Debug, PartialEq)]
pub enum JobStatus {
    Queued,
    Running,
    Paused,
    Done,
    Failed(String),
    Cancelled,
}

#[derive(Clone, Debug)]
pub enum JobKind {
    YouTube { format: String, format_id: Option<String>, whole_playlist: bool, only_ids: Option<Vec<String>> },
}

#[derive(Clone, Debug)]
pub struct Job {
    pub id: u64,
    pub url: String,
    pub title: String,
    pub kind: JobKind,
    pub status: JobStatus,
    pub item: usize,
    pub items: usize,
    pub current: String,
    pub stage: String,
    pub progress: ProgressLine,
    pub saved: Vec<PathBuf>,
    pub failed: Vec<(String, String, String)>,
    pub keep_in_sync: bool,
}

pub struct Queue {
    pub jobs: Mutex<Vec<Job>>,
    next_id: AtomicU64,
    /// Running yt-dlp processes: process key → (job id, child).
    children: Mutex<std::collections::HashMap<u64, (u64, Child)>>,
    /// Jobs that have a worker thread.
    active: Mutex<std::collections::HashSet<u64>>,
    /// yt-dlp processes running, capped at DlEnv::parallel.
    slots: (Mutex<usize>, Condvar),
}

#[derive(Clone)]
pub struct DlEnv {
    pub db: Db,
    pub youtube_dir: PathBuf,
    pub rate_limit: String,
    pub item_delay: u64,
    /// Songs downloaded at the same time.
    pub parallel: usize,
    pub ctx: egui::Context,
}

impl Queue {
    pub fn new() -> Arc<Queue> {
        Arc::new(Queue { jobs: Mutex::new(vec![]), next_id: AtomicU64::new(1), children: Mutex::default(), active: Mutex::default(), slots: (Mutex::new(0), Condvar::new()) })
    }

    pub fn snapshot(&self) -> Vec<Job> {
        self.jobs.lock().unwrap().clone()
    }

    pub fn busy(&self) -> bool {
        self.jobs.lock().unwrap().iter().any(|j| matches!(j.status, JobStatus::Queued | JobStatus::Running))
    }

    pub fn enqueue(self: &Arc<Self>, url: &str, title: &str, kind: JobKind, keep_in_sync: bool, env: DlEnv) {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        self.jobs.lock().unwrap().push(Job {
            id,
            url: url.to_string(),
            title: if title.is_empty() { url.to_string() } else { title.to_string() },
            kind,
            status: JobStatus::Queued,
            item: 0,
            items: 0,
            current: String::new(),
            stage: "Waiting".into(),
            progress: ProgressLine::default(),
            saved: vec![],
            failed: vec![],
            keep_in_sync,
        });
        self.pump(env);
    }

    fn update(&self, id: u64, f: impl FnOnce(&mut Job)) {
        if let Some(j) = self.jobs.lock().unwrap().iter_mut().find(|j| j.id == id) {
            f(j);
        }
    }

    pub fn pause(&self, id: u64) {
        self.update(id, |j| {
            if matches!(j.status, JobStatus::Queued | JobStatus::Running) {
                j.status = JobStatus::Paused;
                j.stage = "Paused".into();
            }
        });
        self.interrupt_if_running(id);
    }

    pub fn cancel(&self, id: u64) {
        self.update(id, |j| {
            if !matches!(j.status, JobStatus::Done) {
                j.status = JobStatus::Cancelled;
                j.stage = "Cancelled".into();
            }
        });
        self.interrupt_if_running(id);
    }

    fn interrupt_if_running(&self, id: u64) {
        for (job, c) in self.children.lock().unwrap().values_mut() {
            if *job == id {
                let _ = c.kill();
            }
        }
    }

    pub fn resume(self: &Arc<Self>, id: u64, env: DlEnv) {
        self.update(id, |j| {
            if matches!(j.status, JobStatus::Paused | JobStatus::Failed(_) | JobStatus::Cancelled) {
                j.status = JobStatus::Queued;
                j.stage = "Waiting".into();
            }
        });
        self.pump(env);
    }

    pub fn remove(&self, id: u64) {
        self.jobs.lock().unwrap().retain(|j| j.id != id || matches!(j.status, JobStatus::Running));
    }

    pub fn clear_finished(&self) {
        self.jobs.lock().unwrap().retain(|j| !matches!(j.status, JobStatus::Done | JobStatus::Cancelled));
    }

    /// A new job with just the failed videos of a playlist job.
    pub fn retry_failed(self: &Arc<Self>, id: u64, env: DlEnv) {
        let Some(j) = self.jobs.lock().unwrap().iter().find(|j| j.id == id).cloned() else { return };
        let JobKind::YouTube { format, format_id, .. } = j.kind;
        let ids: Vec<String> = j.failed.iter().map(|f| f.0.clone()).filter(|i| !i.is_empty()).collect();
        if !ids.is_empty() {
            let kind = JobKind::YouTube { format, format_id, whole_playlist: true, only_ids: Some(ids) };
            self.enqueue(&j.url, &format!("{} (retry failed)", j.title), kind, false, env);
        }
    }

    /// Starts queued jobs, up to `env.parallel` at once.
    fn pump(self: &Arc<Self>, env: DlEnv) {
        let mut active = self.active.lock().unwrap();
        while active.len() < env.parallel.max(1) {
            let next = self.jobs.lock().unwrap().iter().find(|j| j.status == JobStatus::Queued && !active.contains(&j.id)).map(|j| j.id);
            let Some(id) = next else { break };
            active.insert(id);
            self.update(id, |j| {
                j.status = JobStatus::Running;
                j.stage = "Starting".into();
            });
            env.ctx.request_repaint();
            let (q, env) = (self.clone(), env.clone());
            std::thread::spawn(move || {
                let res = q.run_job(id, &env);
                q.update(id, |j| {
                    if j.status == JobStatus::Running {
                        j.status = match res {
                            Ok(()) if j.saved.is_empty() && j.failed.is_empty() && j.stage != "Already downloaded, skipped" && j.stage != "Up to date" => {
                                JobStatus::Failed("Nothing was saved".into())
                            }
                            Ok(()) => JobStatus::Done,
                            Err(e) => JobStatus::Failed(e),
                        };
                        if j.status == JobStatus::Done {
                            j.stage = "Done".into();
                            j.progress.percent = 100.0;
                        }
                    }
                });
                env.ctx.request_repaint();
                q.active.lock().unwrap().remove(&id);
                q.pump(env);
            });
        }
    }

    fn stopped(&self, id: u64) -> bool {
        self.jobs.lock().unwrap().iter().find(|j| j.id == id).map(|j| j.status != JobStatus::Running).unwrap_or(true)
    }

    fn run_job(&self, id: u64, env: &DlEnv) -> Result<(), String> {
        let job = self.jobs.lock().unwrap().iter().find(|j| j.id == id).cloned().ok_or("gone")?;
        if deno_path().is_none() {
            self.update(id, |j| j.stage = "Getting Deno (needed for YouTube)…".into());
            env.ctx.request_repaint();
            ensure_deno()?;
        }
        let ctx_for = |key: &str| ArgCtx {
            print_file: std::env::temp_dir().join(format!("projectaudio-paths-{}-{id}-{}.txt", std::process::id(), safe_name(key))),
            ffmpeg: ffmpeg_dir(),
            // "Balanced" is 2 MB/s in total, shared by the downloads running at once, so radio keeps bandwidth.
            rate_limit: if env.rate_limit.is_empty() { format!("{}K", 2048 / env.parallel.max(1)) } else { env.rate_limit.clone() },
        };
        let JobKind::YouTube { format, format_id, whole_playlist, only_ids } = &job.kind;
        if !whole_playlist {
            let ctx = ctx_for("single");
            let mut args = youtube_args(&ctx, &env.youtube_dir, format, format_id.as_deref(), false, None);
            args.push(job.url.clone());
            let r = self.run_process(id, &args, env);
            self.collect(id, &ctx.print_file, env);
            let (ok, err) = r?;
            if !ok && !self.stopped(id) {
                return Err(friendly_error(&err));
            }
            return Ok(());
        }
        // Playlist: list it, then one video per run, `env.parallel` runs at a time.
        self.update(id, |j| j.stage = "Reading playlist…".into());
        env.ctx.request_repaint();
        let list = list_playlist(&job.url)?;
        let folder = safe_name(if list.title.is_empty() { "Playlist" } else { &list.title });
        let dir = env.youtube_dir.join(&folder);
        let existing = existing_ids(&dir);
        let entries: Vec<(String, String)> = list
            .entries
            .iter()
            .filter(|(vid, _)| only_ids.as_ref().map(|o| o.contains(vid)).unwrap_or(true))
            .cloned()
            .collect();
        let n = entries.len();
        self.update(id, |j| {
            j.items = n;
            j.item = 0;
            j.stage = "Downloading".into();
            if j.title == j.url {
                j.title = list.title.clone();
            }
        });
        let next = AtomicUsize::new(0);
        let done = AtomicUsize::new(0);
        let any_new = AtomicBool::new(false);
        let workers = env.parallel.clamp(1, 16).min(n.max(1));
        std::thread::scope(|s| {
            for _ in 0..workers {
                s.spawn(|| {
                    let mut first = true;
                    loop {
                        if self.stopped(id) {
                            break;
                        }
                        let Some((vid, title)) = entries.get(next.fetch_add(1, Ordering::SeqCst)) else { break };
                        if !existing.contains(vid) {
                            if !first && env.item_delay > 0 {
                                sleep_unless(env.item_delay, || self.stopped(id));
                            }
                            first = false;
                            any_new.store(true, Ordering::SeqCst);
                            self.update(id, |j| j.current = title.clone());
                            env.ctx.request_repaint();
                            let ctx = ctx_for(vid);
                            let mut args = youtube_args(&ctx, &env.youtube_dir, format, format_id.as_deref(), false, Some(&folder));
                            args.push(format!("https://www.youtube.com/watch?v={vid}"));
                            self.download_one(id, vid, title, &args, &ctx.print_file, env);
                        }
                        let d = done.fetch_add(1, Ordering::SeqCst) + 1;
                        self.update(id, |j| j.item = d);
                    }
                });
            }
        });
        if !any_new.load(Ordering::SeqCst) && !self.stopped(id) {
            self.update(id, |j| j.stage = "Up to date".into());
        }
        Ok(())
    }

    /// One playlist video, with a single retry after a rate-limit pause.
    fn download_one(&self, id: u64, vid: &str, title: &str, args: &[String], print_file: &Path, env: &DlEnv) {
        for attempt in 0..2 {
            let _ = std::fs::remove_file(print_file);
            let r = self.run_process(id, args, env);
            let got = self.collect(id, print_file, env);
            if self.stopped(id) || got > 0 {
                return;
            }
            let err = match r {
                Ok((true, _)) => return,
                Ok((false, err)) | Err(err) => err,
            };
            if classify(&err) == ErrKind::RateLimited && attempt == 0 {
                self.update(id, |j| j.stage = "Rate-limited: waiting 60 s".into());
                env.ctx.request_repaint();
                sleep_unless(60, || self.stopped(id));
                continue;
            }
            let msg = friendly_error(&err);
            self.update(id, |j| j.failed.push((vid.to_string(), title.to_string(), msg)));
            env.ctx.request_repaint();
            return;
        }
    }

    /// Files listed in the print file: index them, remember them.
    fn collect(&self, id: u64, print_file: &Path, env: &DlEnv) -> usize {
        let text = std::fs::read_to_string(print_file).unwrap_or_default();
        let _ = std::fs::remove_file(print_file);
        let paths: Vec<PathBuf> = text.lines().map(str::trim).filter(|l| !l.is_empty() && *l != "NA").map(PathBuf::from).filter(|p| p.exists()).collect();
        if !paths.is_empty() {
            crate::scanner::index_files(&env.db, &paths);
            let n = paths.len();
            self.update(id, |j| j.saved.extend(paths));
            env.ctx.request_repaint();
            return n;
        }
        0
    }

    /// Runs yt-dlp, streaming progress into the job. Returns (success, stderr).
    fn run_process(&self, id: u64, args: &[String], env: &DlEnv) -> Result<(bool, String), String> {
        let exe = ytdlp_path().ok_or("yt-dlp isn't installed. Go to Settings → Downloads → Install yt-dlp.")?;
        let _slot = self.take_slot(id, env);
        if self.stopped(id) {
            return Ok((false, String::new()));
        }
        let mut child = command(&exe).args(args).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(|e| format!("Couldn't start yt-dlp: {e}"))?;
        let stdout = child.stdout.take().unwrap();
        let mut stderr = child.stderr.take().unwrap();
        let key = self.next_id.fetch_add(1, Ordering::SeqCst) + (1 << 40);
        self.children.lock().unwrap().insert(key, (id, child));
        let err_thread = std::thread::spawn(move || {
            let mut b = Vec::new();
            let _ = stderr.read_to_end(&mut b);
            String::from_utf8_lossy(&b).into_owned()
        });
        let mut last = Instant::now();
        // Read to the end even past bad bytes: closing the pipe early makes yt-dlp fail with
        // "[Errno 22] Invalid argument" on Windows.
        for line in BufReader::new(stdout).split(b'\n').map_while(Result::ok).map(|l| String::from_utf8_lossy(&l).trim_end_matches('\r').to_string()) {
            let p = parse_progress(&line);
            let counter = item_counter(&line);
            let st = stage(&line);
            self.update(id, |j| {
                if let Some(p) = p {
                    j.progress = p;
                }
                if let Some((i, n)) = counter {
                    if !matches!(&j.kind, JobKind::YouTube { whole_playlist: true, .. }) {
                        j.item = i;
                        j.items = n;
                    }
                }
                if let Some(s) = st {
                    j.stage = s.into();
                }
            });
            if last.elapsed() > Duration::from_millis(250) {
                last = Instant::now();
                env.ctx.request_repaint();
            }
        }
        let status = self.children.lock().unwrap().remove(&key).map(|(_, mut c)| c.wait());
        let err = err_thread.join().unwrap_or_default();
        Ok((status.and_then(|s| s.ok()).map(|s| s.success()).unwrap_or(false), err))
    }
}

/// Frees a yt-dlp slot when dropped.
struct Slot<'a>(&'a (Mutex<usize>, Condvar));

impl Drop for Slot<'_> {
    fn drop(&mut self) {
        *self.0.0.lock().unwrap() -= 1;
        self.0.1.notify_all();
    }
}

impl Queue {
    fn take_slot(&self, id: u64, env: &DlEnv) -> Slot<'_> {
        let (m, cv) = &self.slots;
        let mut n = m.lock().unwrap();
        while *n >= env.parallel.max(1) && !self.stopped(id) {
            n = cv.wait_timeout(n, Duration::from_millis(200)).unwrap().0;
        }
        *n += 1;
        Slot(&self.slots)
    }
}

fn sleep_unless(secs: u64, stop: impl Fn() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while Instant::now() < end && !stop() {
        std::thread::sleep(Duration::from_millis(200));
    }
}

/// Video ids already saved in a playlist folder (`… [id].ext`).
pub fn existing_ids(dir: &Path) -> std::collections::HashSet<String> {
    std::fs::read_dir(dir)
        .map(|rd| rd.flatten().filter_map(|e| crate::scanner::youtube_id(&e.path().to_string_lossy())).collect())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn progress_lines() {
        let p = parse_progress("[download]  42.3% of ~  3.21MiB at  1.20MiB/s ETA 00:02 (frag 3/10)").unwrap();
        assert_eq!(p.percent, 42.3);
        assert_eq!(p.size.as_deref(), Some("3.21MiB"));
        assert_eq!(p.speed.as_deref(), Some("1.20MiB/s"));
        assert_eq!(p.eta.as_deref(), Some("00:02"));
        assert_eq!(item_counter("[download] Downloading item 4 of 300"), Some((4, 300)));
        assert_eq!(stage("[ExtractAudio] Destination: x.m4a"), Some("Converting"));
    }

    #[test]
    fn errors() {
        assert_eq!(classify("ERROR: Video unavailable"), ErrKind::Unavailable);
        assert_eq!(classify("HTTP Error 429: Too Many Requests"), ErrKind::RateLimited);
        assert_eq!(last_error_line("a\nERROR: boom\nwarn"), "ERROR: boom");
    }

    #[test]
    fn youtube_without_ffmpeg_skips_conversion() {
        let ctx = ArgCtx { print_file: "p".into(), ffmpeg: None, rate_limit: "".into() };
        let a = youtube_args(&ctx, Path::new("/o"), "mp3", None, false, None);
        assert!(!a.contains(&"-x".to_string()));
        assert!(a.contains(&"bestaudio[ext=m4a]/bestaudio/best".to_string()));
        assert!(a.windows(2).any(|w| w[0] == "--limit-rate" && w[1] == "2M"));
        assert!(a.contains(&"--no-playlist".to_string()));
    }
}
