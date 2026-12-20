//! Settings (one JSON file) and the folders the app uses.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

use crate::audio::dsp::EqSettings;

/// Built-in Radiko proxy key, taken from the environment at build time so it
/// never sits in the source tree (`RADIKO_PROXY_KEY=... cargo build`).
pub const BUILTIN_RADIKO_KEY: Option<&str> = option_env!("RADIKO_PROXY_KEY");
pub const DEFAULT_RADIKO_BASE: &str = "https://radio.sutekihost.com/v1/radiko";

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct PlaylistSync {
    pub url: String,
    pub title: String,
    pub format: String,
    pub auto: bool,
    pub last_sync: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct DvrTimer {
    pub id: u64,
    pub station_key: String,
    pub station_name: String,
    /// Stream URL for plain stations; empty for Radiko (rebuilt at start).
    pub stream_url: String,
    pub radiko_id: Option<String>,
    /// Radiko timefree: save from the replay after the show ends.
    pub timefree: Option<(String, String)>,
    pub title: String,
    pub start_ms: i64,
    pub end_ms: i64,
    /// scheduled | recording | done | missed | failed | cancelled
    pub status: String,
    pub note: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub setup_done: bool,
    pub storage_dir: PathBuf,
    pub scan_folders: Vec<PathBuf>,
    pub dark_mode: bool,
    pub animations: bool,
    pub volume: f32,
    pub muted: bool,
    pub speed: f32,
    /// off | all | one
    pub repeat: String,
    pub radiko_base: String,
    /// Empty = built-in key.
    pub radiko_key: String,
    pub radiko_area: String,
    pub eq_same_for_all: bool,
    pub eq_all: EqSettings,
    pub eq_music: EqSettings,
    pub eq_radio: EqSettings,
    pub eq_podcasts: EqSettings,
    pub ytdlp_format: String,
    /// "" = Balanced (2M), "none" = unlimited, else a yt-dlp rate like "5M".
    pub ytdlp_rate_limit: String,
    pub ytdlp_item_delay_secs: u64,
    /// Songs downloaded at the same time.
    pub ytdlp_parallel: usize,
    pub ytdlp_output_dir: Option<PathBuf>,
    pub playlist_sync_hours: u64,
    pub playlist_syncs: Vec<PlaylistSync>,
    pub dvr_timers: Vec<DvrTimer>,
    pub rb_mirror: String,
    pub podcast_country: String,
    /// Saved queue, index and position (seconds). Radiko URLs are rebuilt on play.
    pub queue: Vec<crate::audio::player::Source>,
    pub queue_index: usize,
    pub queue_position: f64,
}

impl Default for Settings {
    fn default() -> Self {
        let music = directories::UserDirs::new()
            .and_then(|u| u.audio_dir().map(Path::to_path_buf))
            .unwrap_or_else(|| home().join("Music"));
        Settings {
            setup_done: false,
            storage_dir: music.join("ProjectAudio"),
            scan_folders: vec![music],
            dark_mode: true,
            animations: true,
            volume: 0.8,
            muted: false,
            speed: 1.0,
            repeat: "off".into(),
            radiko_base: DEFAULT_RADIKO_BASE.into(),
            radiko_key: String::new(),
            radiko_area: String::new(),
            eq_same_for_all: true,
            eq_all: EqSettings::default(),
            eq_music: EqSettings::default(),
            eq_radio: EqSettings::default(),
            eq_podcasts: EqSettings::default(),
            ytdlp_format: "m4a".into(),
            ytdlp_rate_limit: String::new(),
            ytdlp_item_delay_secs: 0,
            ytdlp_parallel: 3,
            ytdlp_output_dir: None,
            playlist_sync_hours: 24,
            playlist_syncs: vec![],
            dvr_timers: vec![],
            rb_mirror: String::new(),
            podcast_country: "us".into(),
            queue: vec![],
            queue_index: 0,
            queue_position: 0.0,
        }
    }
}

fn home() -> PathBuf {
    directories::BaseDirs::new().map(|b| b.home_dir().to_path_buf()).unwrap_or_else(|| PathBuf::from("."))
}

/// Private app data: database, settings, caches, tools.
pub fn data_dir() -> PathBuf {
    let d = directories::ProjectDirs::from("", "", "ProjectAudio")
        .map(|p| p.data_dir().to_path_buf())
        .unwrap_or_else(|| home().join(".projectaudio"));
    let _ = std::fs::create_dir_all(&d);
    d
}

pub fn cache_dir() -> PathBuf {
    let d = data_dir().join("cache");
    let _ = std::fs::create_dir_all(&d);
    d
}

impl Settings {
    fn path() -> PathBuf {
        data_dir().join("settings.json")
    }

    pub fn load() -> Settings {
        std::fs::read_to_string(Self::path())
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) {
        let tmp = Self::path().with_extension("tmp");
        if let Ok(s) = serde_json::to_string_pretty(self) {
            if std::fs::write(&tmp, s).is_ok() {
                let _ = std::fs::rename(&tmp, Self::path());
            }
        }
    }

    pub fn radiko_key(&self) -> String {
        if self.radiko_key.trim().is_empty() {
            BUILTIN_RADIKO_KEY.unwrap_or("").to_string()
        } else {
            self.radiko_key.trim().to_string()
        }
    }

    pub fn folder(&self, name: &str) -> PathBuf {
        let d = self.storage_dir.join(name);
        let _ = std::fs::create_dir_all(&d);
        d
    }

    pub fn music_dir(&self) -> PathBuf { self.folder("Music") }
    pub fn podcasts_dir(&self) -> PathBuf { self.folder("Podcasts") }
    pub fn recordings_dir(&self) -> PathBuf { self.folder("Recordings") }
    pub fn youtube_dir(&self) -> PathBuf {
        self.ytdlp_output_dir.clone().map(|d| d.join("YouTube")).unwrap_or_else(|| self.folder("YouTube"))
    }
    pub fn soundcloud_dir(&self) -> PathBuf {
        self.ytdlp_output_dir.clone().map(|d| d.join("SoundCloud")).unwrap_or_else(|| self.folder("SoundCloud"))
    }

    /// Every folder the library scanner walks: user folders plus app folders.
    pub fn all_scan_folders(&self) -> Vec<PathBuf> {
        let mut v = self.scan_folders.clone();
        for d in [self.music_dir(), self.youtube_dir(), self.soundcloud_dir(), self.podcasts_dir(), self.recordings_dir()] {
            if !v.iter().any(|p| d.starts_with(p)) {
                v.push(d);
            }
        }
        v
    }

    pub fn eq_for(&self, target: crate::audio::dsp::EqTarget) -> &EqSettings {
        use crate::audio::dsp::EqTarget::*;
        if self.eq_same_for_all {
            return &self.eq_all;
        }
        match target {
            Music => &self.eq_music,
            Radio => &self.eq_radio,
            Podcasts => &self.eq_podcasts,
        }
    }

    pub fn eq_for_mut(&mut self, target: crate::audio::dsp::EqTarget) -> &mut EqSettings {
        use crate::audio::dsp::EqTarget::*;
        if self.eq_same_for_all {
            return &mut self.eq_all;
        }
        match target {
            Music => &mut self.eq_music,
            Radio => &mut self.eq_radio,
            Podcasts => &mut self.eq_podcasts,
        }
    }
}

pub const AUDIO_EXTENSIONS: &[&str] = &[
    "mp3", "flac", "aac", "m4a", "ogg", "oga", "opus", "wav", "wma", "ts", "webm", "mp4", "mka", "aiff", "aif", "alac", "caf",
];

pub fn is_audio_file(p: &Path) -> bool {
    p.extension()
        .and_then(|e| e.to_str())
        .map(|e| AUDIO_EXTENSIONS.contains(&e.to_ascii_lowercase().as_str()))
        .unwrap_or(false)
}

pub fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

pub fn human_bytes(n: u64) -> String {
    const U: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut v = n as f64;
    let mut i = 0;
    while v >= 1024.0 && i < U.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 { format!("{n} B") } else { format!("{v:.1} {}", U[i]) }
}

pub fn fmt_time(secs: f64) -> String {
    if !secs.is_finite() || secs < 0.0 {
        return "--:--".into();
    }
    let s = secs as u64;
    if s >= 3600 { format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60) } else { format!("{}:{:02}", s / 60, s % 60) }
}

/// A file name safe on Windows and Linux.
pub fn safe_name(s: &str) -> String {
    let t: String = s
        .chars()
        .map(|c| if "<>:\"/\\|?*".contains(c) || c.is_control() { '_' } else { c })
        .collect();
    let t = t.trim().trim_end_matches('.').to_string();
    if t.is_empty() { "untitled".into() } else { t.chars().take(150).collect() }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn formats() {
        assert_eq!(human_bytes(1536), "1.5 KB");
        assert_eq!(fmt_time(3725.0), "1:02:05");
        assert_eq!(safe_name("a/b: c?"), "a_b_ c_");
        assert!(is_audio_file(Path::new("x/Song.MP3")));
    }
}
