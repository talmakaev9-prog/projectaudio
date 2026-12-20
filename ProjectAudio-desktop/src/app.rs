//! The application: state, background tasks, navigation, player bar,
//! equalizer, toasts with undo, media keys, DVR and playlist-sync timers.

use crossbeam_channel::{Receiver, Sender, unbounded};
use egui::{Color32, RichText, Vec2};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::audio::dsp::{self, EqTarget};
use crate::audio::player::{Kind, Player, Repeat, Sleep, Source};
use crate::audio::{Engine, Status};
use crate::config::{Settings, fmt_time, now_ms};
use crate::db::{Db, Episode, Podcast, Station, Track};
use crate::downloads;
use crate::radio::{Program, Radiko, RadikoStation};
use crate::recorder;
use crate::ui;

pub type Job = Box<dyn FnOnce(&mut App) + Send>;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Tab {
    Music,
    Radio,
    Podcasts,
    Downloads,
    Files,
    Recordings,
    Settings,
}

pub struct Toast {
    pub text: String,
    pub until: Instant,
    pub undo: Option<Box<dyn FnOnce(&mut App)>>,
    pub on_expire: Option<Box<dyn FnOnce(&mut App)>>,
}

pub struct App {
    pub ctx: egui::Context,
    pub settings: Settings,
    pub db: Db,
    pub player: Player,
    pub dl: Arc<downloads::Queue>,
    pub tab: Tab,
    pub tx: Sender<Job>,
    rx: Receiver<Job>,
    pub toasts: Vec<Toast>,
    pub show_eq: bool,
    pub show_queue: bool,
    pub radiko_cfg: Arc<Mutex<(String, String)>>,
    pub recordings: Vec<recorder::Active>,
    pub music: ui::music::MusicUi,
    pub radio: ui::radio::RadioUi,
    pub podcasts: ui::podcasts::PodcastsUi,
    pub downloads: ui::downloads::DownloadsUi,
    pub files: ui::files::FilesUi,
    pub recs: ui::recordings::RecordingsUi,
    pub prefs: ui::settings::SettingsUi,
    pub tracks: Vec<Track>,
    tracks_version: u64,
    pub scanning: Option<Arc<crate::scanner::ScanProgress>>,
    last_dvr: Instant,
    last_sync_check: Instant,
    last_settings_save: Instant,
    media: Option<souvlaki::MediaControls>,
    media_rx: Option<Receiver<souvlaki::MediaControlEvent>>,
    media_last: (String, bool),
    media_tried: bool,
    seek_drag: Option<f64>,
    pub save_needed: bool,
}

impl App {
    pub fn new(cc: &eframe::CreationContext<'_>) -> App {
        egui_extras::install_image_loaders(&cc.egui_ctx);
        load_cjk_font(&cc.egui_ctx);
        let settings = Settings::load();
        apply_theme(&cc.egui_ctx, &settings);
        crate::radio::set_cached_mirror(&settings.rb_mirror);
        let db = Db::open(&crate::config::data_dir().join("library.db")).expect("can't open the library database");
        let mut player = Player::new(Engine::new());
        player.volume = settings.volume;
        player.muted = settings.muted;
        player.speed = settings.speed;
        player.repeat = Repeat::from_str(&settings.repeat);
        player.apply_volume();
        let radiko_cfg = Arc::new(Mutex::new((settings.radiko_base.clone(), settings.radiko_key())));
        {
            let cfg = radiko_cfg.clone();
            player.resolver = Box::new(move |s: &Source| resolve(s, &cfg.lock().unwrap()));
        }
        let (tx, rx) = unbounded();
        let mut app = App {
            ctx: cc.egui_ctx.clone(),
            db,
            player,
            dl: downloads::Queue::new(),
            tab: Tab::Music,
            tx,
            rx,
            toasts: vec![],
            show_eq: false,
            show_queue: false,
            radiko_cfg,
            recordings: vec![],
            music: Default::default(),
            radio: Default::default(),
            podcasts: Default::default(),
            downloads: Default::default(),
            files: Default::default(),
            recs: Default::default(),
            prefs: Default::default(),
            tracks: vec![],
            tracks_version: 0,
            scanning: None,
            last_dvr: Instant::now() - Duration::from_secs(60),
            last_sync_check: Instant::now() - Duration::from_secs(3600),
            last_settings_save: Instant::now(),
            media: None,
            media_rx: None,
            media_last: (String::new(), false),
            media_tried: false,
            seek_drag: None,
            save_needed: false,
            settings,
        };
        let q = app.settings.queue.clone();
        let (idx, pos) = (app.settings.queue_index, app.settings.queue_position);
        app.player.restore(&app.db, q, idx, pos);
        app.apply_eq();
        // Recordings cut off when the app closed: point them at the real file.
        for r in app.db.recordings().into_iter().filter(|r| r.status == "recording") {
            let p = PathBuf::from(&r.path);
            let found = ["aac", "mp3", "ogg", "flac"].iter().map(|e| p.with_extension(e)).chain([p.clone()]).find(|c| c.is_file());
            match found {
                Some(f) => {
                    let size = std::fs::metadata(&f).map(|m| m.len() as i64).unwrap_or(0);
                    app.db.finish_recording(r.id, &f.to_string_lossy(), size, "done");
                }
                None => app.db.finish_recording(r.id, &r.path, 0, "failed"),
            }
        }
        if app.settings.setup_done {
            app.start_scan();
        }
        app
    }

    // ------------------------------------------------------------ helpers

    /// Runs `work` on a thread, then `done` on the UI thread.
    pub fn bg<T: Send + 'static>(&self, work: impl FnOnce() -> T + Send + 'static, done: impl FnOnce(&mut App, T) + Send + 'static) {
        let tx = self.tx.clone();
        let ctx = self.ctx.clone();
        std::thread::spawn(move || {
            let r = work();
            let _ = tx.send(Box::new(move |app: &mut App| done(app, r)));
            ctx.request_repaint();
        });
    }

    pub fn toast(&mut self, text: impl Into<String>) {
        self.toasts.push(Toast { text: text.into(), until: Instant::now() + Duration::from_secs(4), undo: None, on_expire: None });
    }

    pub fn toast_undo(&mut self, text: impl Into<String>, undo: impl FnOnce(&mut App) + 'static, on_expire: impl FnOnce(&mut App) + 'static) {
        self.toasts.push(Toast { text: text.into(), until: Instant::now() + Duration::from_secs(6), undo: Some(Box::new(undo)), on_expire: Some(Box::new(on_expire)) });
    }

    pub fn save_settings(&mut self) {
        self.save_needed = true;
    }

    pub fn radiko(&self) -> Radiko {
        Radiko::new(&self.settings.radiko_base, &self.settings.radiko_key())
    }

    pub fn update_radiko_cfg(&mut self) {
        *self.radiko_cfg.lock().unwrap() = (self.settings.radiko_base.clone(), self.settings.radiko_key());
    }

    pub fn apply_eq(&mut self) {
        let target = self.player.current().map(|s| s.eq_target()).unwrap_or(EqTarget::Music);
        self.player.engine.set_eq(dsp::plan_gains(self.settings.eq_for(target)));
    }

    pub fn dl_env(&self) -> downloads::DlEnv {
        downloads::DlEnv {
            db: self.db.clone(),
            youtube_dir: self.settings.youtube_dir(),
            rate_limit: self.settings.ytdlp_rate_limit.clone(),
            item_delay: self.settings.ytdlp_item_delay_secs,
            parallel: self.settings.ytdlp_parallel,
            ctx: self.ctx.clone(),
        }
    }

    pub fn start_scan(&mut self) {
        if self.scanning.is_some() {
            return;
        }
        let progress = Arc::new(crate::scanner::ScanProgress::default());
        self.scanning = Some(progress.clone());
        let (db, folders) = (self.db.clone(), self.settings.all_scan_folders());
        self.bg(
            move || crate::scanner::scan(&db, &folders, &progress),
            |app, (added, removed)| {
                app.scanning = None;
                if added + removed > 0 {
                    app.toast(format!("Library updated: {added} added or changed, {removed} removed"));
                }
            },
        );
    }

    pub fn refresh_tracks(&mut self) {
        if self.tracks_version != self.db.version() {
            self.tracks_version = self.db.version();
            self.tracks = self.db.tracks();
        }
    }

    // ------------------------------------------------------------ sources

    pub fn play(&mut self, sources: Vec<Source>, index: usize) {
        if sources.is_empty() {
            return;
        }
        self.player.set_queue(&self.db, sources, index);
        self.apply_eq();
    }

    pub fn play_next(&mut self, sources: Vec<Source>) {
        let n = sources.len();
        if self.player.queue.is_empty() {
            return self.play(sources, 0);
        }
        self.player.play_next_in_queue(sources);
        self.toast(format!("{n} item{} will play next", if n == 1 { "" } else { "s" }));
    }

    pub fn enqueue(&mut self, sources: Vec<Source>) {
        let n = sources.len();
        if self.player.queue.is_empty() {
            return self.play(sources, 0);
        }
        self.player.add_to_queue(sources);
        self.toast(format!("Added {n} to the queue"));
    }

    pub fn record_current(&mut self) {
        let Some(src) = self.player.current().cloned() else { return };
        if self.recordings.iter().any(|r| !r.finished.load(std::sync::atomic::Ordering::SeqCst) && r.station == src.title) {
            return self.toast("Already recording this station");
        }
        let src = resolve(&src, &self.radiko_cfg.lock().unwrap());
        let title = self.player.engine.state().icy.unwrap_or_default();
        let title = if src.kind == Kind::Radiko { src.subtitle.clone() } else { title };
        let a = recorder::start(&self.db, &self.settings.recordings_dir(), &src.uri, &src.title, &title, None, None);
        self.recordings.push(a);
        self.toast(format!("Recording {}. Stop it from the red REC button; find it under Recordings.", src.title));
    }

    pub fn stop_recording(&mut self, db_id: i64) {
        for r in &self.recordings {
            if r.db_id == db_id {
                r.stop.store(true, std::sync::atomic::Ordering::SeqCst);
            }
        }
        self.toast("Recording stopped. It's saved under Recordings.");
    }

    // --------------------------------------------------------------- tick

    fn tick(&mut self) {
        while let Ok(job) = self.rx.try_recv() {
            job(self);
        }
        self.player.tick(&self.db);
        for n in std::mem::take(&mut self.player.notices) {
            self.toast(n);
        }
        // EQ follows what is playing.
        self.apply_eq();
        // Toasts that expire run their commit action (e.g. delete for real).
        let now = Instant::now();
        let mut expired = vec![];
        self.toasts.retain_mut(|t| {
            if t.until <= now {
                if let Some(f) = t.on_expire.take() {
                    expired.push(f);
                }
                false
            } else {
                true
            }
        });
        for f in expired {
            f(self);
        }
        // Finished recordings.
        self.recordings.retain(|r| !r.finished.load(std::sync::atomic::Ordering::SeqCst) || r.started.elapsed() < Duration::from_secs(2));
        if self.last_dvr.elapsed() > Duration::from_secs(10) {
            self.last_dvr = Instant::now();
            self.check_dvr();
        }
        if self.last_sync_check.elapsed() > Duration::from_secs(3600) {
            self.last_sync_check = Instant::now();
            self.sync_due_playlists(false);
        }
        let st = self.player.engine.state();
        self.settings.queue = self.player.queue.clone();
        self.settings.queue_index = self.player.index;
        if matches!(st.status, Status::Playing | Status::Paused) && !st.live {
            self.settings.queue_position = self.player.engine.position();
        }
        if self.save_needed || self.last_settings_save.elapsed() > Duration::from_secs(30) {
            self.save_needed = false;
            self.last_settings_save = Instant::now();
            self.settings.volume = self.player.volume;
            self.settings.muted = self.player.muted;
            self.settings.speed = self.player.speed;
            self.settings.repeat = self.player.repeat.as_str().into();
            self.settings.rb_mirror = crate::radio::cached_mirror();
            self.settings.save();
        }
        self.media_tick();
    }

    fn check_dvr(&mut self) {
        let now = now_ms();
        let mut changed = false;
        let timers = self.settings.dvr_timers.clone();
        for t in timers.iter().filter(|t| t.status == "scheduled") {
            let start = if t.timefree.is_some() {
                now > t.end_ms + 120_000
            } else {
                now >= t.start_ms - 15_000 && now < t.end_ms
            };
            if start {
                let url = match (&t.radiko_id, &t.timefree) {
                    (Some(id), Some((ft, to))) => self.radiko().timefree_url(id, ft, to),
                    (Some(id), None) => self.radiko().live_url(id),
                    _ => t.stream_url.clone(),
                };
                let until = if t.timefree.is_some() { None } else { Some(t.end_ms) };
                let a = recorder::start(&self.db, &self.settings.recordings_dir(), &url, &t.station_name, &t.title, until, Some(t.id));
                self.recordings.push(a);
                self.set_timer_status(t.id, "recording", "");
                changed = true;
            } else if t.timefree.is_none() && now >= t.end_ms {
                self.set_timer_status(t.id, "missed", "The app wasn't running at the start time");
                changed = true;
            } else if t.timefree.is_some() && now > t.end_ms + 7 * 24 * 3600 * 1000 {
                self.set_timer_status(t.id, "missed", "Older than Radiko's 7-day replay window");
                changed = true;
            }
        }
        // Recording timers that finished.
        let finished: Vec<(u64, bool, Option<String>)> = self
            .recordings
            .iter()
            .filter(|r| r.finished.load(std::sync::atomic::Ordering::SeqCst))
            .filter_map(|r| r.dvr_id.map(|id| (id, r.bytes.load(std::sync::atomic::Ordering::SeqCst) > 0, r.error.lock().unwrap().clone())))
            .collect();
        for (id, ok, err) in finished {
            if self.settings.dvr_timers.iter().any(|t| t.id == id && t.status == "recording") {
                self.set_timer_status(id, if ok { "done" } else { "failed" }, &err.unwrap_or_default());
                changed = true;
            }
        }
        if changed {
            self.save_settings();
        }
    }

    pub fn set_timer_status(&mut self, id: u64, status: &str, note: &str) {
        if let Some(t) = self.settings.dvr_timers.iter_mut().find(|t| t.id == id) {
            t.status = status.into();
            t.note = note.into();
        }
    }

    /// Queues playlists whose sync is due (or all, when `all`).
    pub fn sync_due_playlists(&mut self, all: bool) {
        if downloads::ytdlp_path().is_none() {
            return;
        }
        let interval = self.settings.playlist_sync_hours.max(1) as i64 * 3600 * 1000;
        let now = now_ms();
        let due: Vec<_> = self.settings.playlist_syncs.iter().filter(|p| all || (p.auto && now - p.last_sync >= interval)).cloned().collect();
        for p in due {
            let kind = downloads::JobKind::YouTube { format: p.format.clone(), format_id: None, whole_playlist: true, only_ids: None };
            self.dl.enqueue(&p.url, &format!("Sync: {}", p.title), kind, false, self.dl_env());
            if let Some(s) = self.settings.playlist_syncs.iter_mut().find(|s| s.url == p.url) {
                s.last_sync = now;
            }
            self.save_needed = true;
        }
    }

    // -------------------------------------------------------- media keys

    fn media_tick(&mut self) {
        if let Some(rx) = &self.media_rx {
            let evs: Vec<_> = rx.try_iter().collect();
            for e in evs {
                use souvlaki::MediaControlEvent as E;
                match e {
                    E::Play | E::Pause | E::Toggle => self.player.toggle(&self.db),
                    E::Next => self.player.next(&self.db),
                    E::Previous => self.player.prev(&self.db),
                    E::Stop => self.player.engine.stop(),
                    E::SetPosition(p) => self.player.seek(p.0.as_secs_f64()),
                    E::Seek(d) => self.player.skip_by(if matches!(d, souvlaki::SeekDirection::Forward) { 10.0 } else { -10.0 }),
                    E::SeekBy(d, t) => self.player.skip_by(if matches!(d, souvlaki::SeekDirection::Forward) { t.as_secs_f64() } else { -t.as_secs_f64() }),
                    _ => {}
                }
            }
        }
        let Some(mc) = self.media.as_mut() else { return };
        let st = self.player.engine.state();
        let playing = matches!(st.status, Status::Playing | Status::Buffering);
        let title = self.player.current().map(|s| format!("{}|{}|{:?}", s.title, s.subtitle, st.icy)).unwrap_or_default();
        if (title.clone(), playing) != self.media_last {
            self.media_last = (title, playing);
            if let Some(s) = self.player.current() {
                let art = s.art.as_ref().map(|a| if a.starts_with("http") { a.clone() } else { format!("file://{a}") });
                let artist = st.icy.clone().unwrap_or_else(|| s.subtitle.clone());
                let _ = mc.set_metadata(souvlaki::MediaMetadata {
                    title: Some(&s.title),
                    artist: Some(&artist),
                    album: None,
                    cover_url: art.as_deref(),
                    duration: st.duration.map(Duration::from_secs_f64),
                });
            }
            let _ = mc.set_playback(if playing {
                souvlaki::MediaPlayback::Playing { progress: None }
            } else if self.player.queue.is_empty() {
                souvlaki::MediaPlayback::Stopped
            } else {
                souvlaki::MediaPlayback::Paused { progress: None }
            });
        }
    }

    fn init_media(&mut self, frame: &eframe::Frame) {
        if self.media_tried {
            return;
        }
        self.media_tried = true;
        // souvlaki's MPRIS thread panics when there is no session bus (e.g. a bare X server).
        #[cfg(target_os = "linux")]
        if std::env::var_os("DBUS_SESSION_BUS_ADDRESS").is_none() && !std::env::var_os("XDG_RUNTIME_DIR").map(|d| std::path::Path::new(&d).join("bus").exists()).unwrap_or(false) {
            return;
        }
        #[cfg(windows)]
        let hwnd = {
            use raw_window_handle::{HasWindowHandle, RawWindowHandle};
            match frame.window_handle().map(|h| h.as_raw()) {
                Ok(RawWindowHandle::Win32(h)) => Some(h.hwnd.get() as *mut std::ffi::c_void),
                _ => None,
            }
        };
        #[cfg(not(windows))]
        let hwnd = {
            let _ = frame;
            None
        };
        let cfg = souvlaki::PlatformConfig { display_name: "ProjectAudio", dbus_name: "projectaudio", hwnd };
        if let Ok(mut mc) = souvlaki::MediaControls::new(cfg) {
            let (tx, rx) = unbounded();
            let ctx = self.ctx.clone();
            if mc
                .attach(move |e| {
                    let _ = tx.send(e);
                    ctx.request_repaint();
                })
                .is_ok()
            {
                self.media = Some(mc);
                self.media_rx = Some(rx);
            }
        }
    }

    // ----------------------------------------------------------------- UI

    fn nav(&mut self, ui: &mut egui::Ui) {
        ui.add_space(8.0);
        ui.label(RichText::new("ProjectAudio").heading().strong().color(ui::accent(ui)));
        ui.add_space(12.0);
        let dl_busy = self.dl.busy();
        let rec = self.recordings.iter().any(|r| !r.finished.load(std::sync::atomic::Ordering::SeqCst));
        for (tab, label) in [
            (Tab::Music, "♫  Music".to_string()),
            (Tab::Radio, "📻  Radio".to_string()),
            (Tab::Podcasts, "🎤  Podcasts".to_string()),
            (Tab::Downloads, format!("⬇  Downloads{}", if dl_busy { " •" } else { "" })),
            (Tab::Files, "🗀  Files".to_string()),
            (Tab::Recordings, format!("⏺  Recordings{}", if rec { "  ● REC" } else { "" })),
            (Tab::Settings, "⚙  Settings".to_string()),
        ] {
            let sel = self.tab == tab;
            let b = egui::Button::selectable(sel, RichText::new(label).size(15.0)).min_size(Vec2::new(ui.available_width(), 32.0));
            if ui.add(b).clicked() {
                self.tab = tab;
            }
        }
        if let Some(p) = &self.scanning {
            ui.add_space(12.0);
            ui.horizontal(|ui| {
                ui.spinner();
                ui.label(format!("Scanning… {}", p.found.load(std::sync::atomic::Ordering::Relaxed)));
            });
        }
    }

    fn player_bar(&mut self, ui: &mut egui::Ui) {
        let st = self.player.engine.state();
        let cur = self.player.current().cloned();
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            ui::art(ui, cur.as_ref().and_then(|c| c.art.as_deref()), 52.0);
            ui.vertical(|ui| {
                ui.set_width(260.0);
                match &cur {
                    Some(c) => {
                        ui.label(RichText::new(&c.title).strong()).on_hover_text(&c.title);
                        let sub = st.icy.clone().unwrap_or_else(|| c.subtitle.clone());
                        ui.label(RichText::new(sub).small().weak());
                        let status = match &st.status {
                            Status::Loading => "Connecting…".to_string(),
                            Status::Buffering => "Buffering…".to_string(),
                            Status::Error(e) if self.player.is_reconnecting() => format!("Reconnecting… ({e})"),
                            Status::Error(e) => format!("Error: {e}"),
                            _ => st.info.clone(),
                        };
                        ui.label(RichText::new(status).small().weak());
                    }
                    None => {
                        ui.label(RichText::new("Nothing playing").weak());
                    }
                }
            });
            ui.separator();
            // Transport
            let live = st.live || cur.as_ref().map(|c| c.live).unwrap_or(false);
            if live || cur.as_ref().map(|c| c.kind == Kind::Episode).unwrap_or(false) || st.duration.unwrap_or(0.0) > 1200.0 {
                if !live && ui.button("⟲10").on_hover_text("Back 10 s").clicked() {
                    self.player.skip_by(-10.0);
                }
            }
            if ui.add_enabled(self.player.has_prev(), egui::Button::new(RichText::new("⏮").size(20.0))).clicked() {
                self.player.prev(&self.db);
            }
            let playing = matches!(st.status, Status::Playing | Status::Buffering | Status::Loading);
            if ui.add(egui::Button::new(RichText::new(if playing { "⏸" } else { "▶" }).size(26.0)).min_size(Vec2::splat(44.0)).corner_radius(22.0)).clicked() {
                self.player.toggle(&self.db);
            }
            if ui.add_enabled(self.player.has_next(), egui::Button::new(RichText::new("⏭").size(20.0))).clicked() {
                self.player.next(&self.db);
            }
            if !live && (cur.as_ref().map(|c| c.kind == Kind::Episode).unwrap_or(false) || st.duration.unwrap_or(0.0) > 1200.0) && ui.button("30⟳").on_hover_text("Forward 30 s").clicked() {
                self.player.skip_by(30.0);
            }
            if matches!(st.status, Status::Error(_)) && ui.button("Retry").clicked() {
                self.player.retry(&self.db);
            }
            ui.separator();
            // Seek bar
            let w = (ui.available_width() - 330.0).max(120.0);
            if live {
                ui.label(RichText::new("● LIVE").color(Color32::from_rgb(230, 70, 60)).strong());
                let name = cur.as_ref().map(|c| c.title.clone()).unwrap_or_default();
                let rec = self.recordings.iter().find(|r| !r.finished.load(std::sync::atomic::Ordering::SeqCst) && r.station == name).map(|r| (r.db_id, r.started.elapsed().as_secs_f64()));
                match rec {
                    Some((id, secs)) => {
                        let blink = (ui.input(|i| i.time) * 2.0) as i64 % 2 == 0;
                        let red = Color32::from_rgb(220, 50, 40);
                        let label = RichText::new(format!("{} REC {}   ■ Stop", if blink { "●" } else { "○" }, fmt_time(secs))).color(Color32::WHITE).strong();
                        if ui.add(egui::Button::new(label).fill(red)).on_hover_text("Recording this station. Click to stop; the file is in the Recordings tab.").clicked() {
                            self.stop_recording(id);
                        }
                        ui.ctx().request_repaint_after(Duration::from_millis(500));
                    }
                    None => {
                        if ui.button("⏺ Record").on_hover_text("Record this station to your Recordings folder").clicked() {
                            self.record_current();
                        }
                    }
                }
                ui.add_space((w - 220.0).max(0.0));
            } else {
                let dur = st.duration.unwrap_or(0.0);
                let pos = self.seek_drag.unwrap_or_else(|| self.player.engine.position());
                ui.label(fmt_time(pos));
                let mut v = pos.min(dur.max(0.0));
                let r = ui.add_sized([w - 100.0, 20.0], egui::Slider::new(&mut v, 0.0..=dur.max(0.1)).show_value(false));
                if r.dragged() {
                    self.seek_drag = Some(v);
                } else if r.drag_stopped() || r.clicked() || (r.changed() && !r.dragged()) {
                    self.seek_drag = None;
                    self.player.seek(v);
                }
                ui.label(if dur > 0.0 { fmt_time(dur) } else { "--:--".into() });
            }
            ui.separator();
            // Volume
            if ui.button(if self.player.muted || self.player.volume == 0.0 { "🔇" } else { "🔊" }).clicked() {
                self.player.muted = !self.player.muted;
                self.player.apply_volume();
                self.save_settings();
            }
            let mut vol = self.player.volume;
            if ui.add_sized([90.0, 20.0], egui::Slider::new(&mut vol, 0.0..=1.0).show_value(false)).changed() {
                self.player.volume = vol;
                self.player.muted = false;
                self.player.apply_volume();
            }
            // Menu: speed, sleep, repeat, shuffle, EQ, queue, record
            let rep = match self.player.repeat {
                Repeat::Off => "🔁",
                Repeat::All => "🔁 all",
                Repeat::One => "🔂 one",
            };
            if ui.selectable_label(self.player.repeat != Repeat::Off, rep).on_hover_text("Repeat").clicked() {
                self.player.repeat = match self.player.repeat {
                    Repeat::Off => Repeat::All,
                    Repeat::All => Repeat::One,
                    Repeat::One => Repeat::Off,
                };
                self.save_settings();
            }
            let eq_on = self.settings.eq_for(cur.as_ref().map(|c| c.eq_target()).unwrap_or(EqTarget::Music)).enabled;
            let eq = ui.selectable_label(eq_on, "EQ").on_hover_text("Equalizer (right-click: Max Bass)");
            if eq.clicked() {
                self.show_eq = !self.show_eq;
            }
            if eq.secondary_clicked() {
                self.toggle_max_bass();
            }
            if ui.selectable_label(self.show_queue, "☰").on_hover_text("Queue and now playing").clicked() {
                self.show_queue = !self.show_queue;
            }
            ui.menu_button("•••", |ui| self.player_menu(ui, live));
        });
        ui.add_space(6.0);
    }

    pub fn toggle_max_bass(&mut self) {
        let target = self.player.current().map(|c| c.eq_target()).unwrap_or(EqTarget::Music);
        let s = self.settings.eq_for_mut(target);
        if s.is_max_bass() {
            s.preset = "flat".into();
            s.enabled = false;
        } else {
            s.preset = "max-bass".into();
            s.enabled = true;
        }
        let on = s.is_max_bass();
        self.apply_eq();
        self.save_settings();
        self.toast(if on { "Max Bass on" } else { "Max Bass off" });
    }

    fn player_menu(&mut self, ui: &mut egui::Ui, live: bool) {
        if !live {
            ui.label("Speed");
            ui.horizontal_wrapped(|ui| {
                for s in [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0] {
                    if ui.selectable_label((self.player.speed - s).abs() < 0.01, format!("{s}×")).clicked() {
                        self.player.set_speed(s);
                        self.save_settings();
                    }
                }
            });
            ui.separator();
        }
        ui.label("Sleep timer");
        ui.horizontal_wrapped(|ui| {
            for m in [5u64, 10, 15, 30, 45, 60, 90] {
                if ui.button(format!("{m} min")).clicked() {
                    self.player.sleep = Sleep::At(Instant::now() + Duration::from_secs(m * 60));
                    self.toast(format!("Pausing in {m} minutes"));
                    ui.close();
                }
            }
            if !live && ui.button("End of item").clicked() {
                self.player.sleep = Sleep::EndOfItem;
                ui.close();
            }
            if self.player.sleep != Sleep::Off && ui.button("Off").clicked() {
                self.player.sleep = Sleep::Off;
                ui.close();
            }
        });
        if let Sleep::At(t) = self.player.sleep {
            ui.label(format!("Pausing in {}", fmt_time(t.saturating_duration_since(Instant::now()).as_secs_f64())));
        }
        ui.separator();
        if ui.button("Shuffle upcoming").clicked() {
            self.player.shuffle_upcoming();
            ui.close();
        }
        if live && ui.button("⏺ Record this station").clicked() {
            self.record_current();
            ui.close();
        }
        if ui.button("Equalizer…").clicked() {
            self.show_eq = true;
            ui.close();
        }
        if ui.button("Stop and clear queue").clicked() {
            self.player.save_position(&self.db);
            self.player.clear_queue();
            ui.close();
        }
    }

    fn queue_panel(&mut self, ui: &mut egui::Ui) {
        let st = self.player.engine.state();
        if let Some(c) = self.player.current().cloned() {
            ui.add_space(8.0);
            ui.vertical_centered(|ui| {
                ui::art(ui, c.art.as_deref(), 200.0);
                ui.add_space(6.0);
                ui.label(RichText::new(&c.title).heading());
                ui.label(RichText::new(&c.subtitle).weak());
                if let Some(t) = &st.icy {
                    ui.label(RichText::new(format!("♪ {t}")).strong());
                }
                if !st.info.is_empty() {
                    ui.label(RichText::new(&st.info).small().weak());
                }
            });
            if c.kind == Kind::Radiko {
                if let Some(p) = self.radio.now.get(c.key.trim_start_matches("radiko:")).cloned() {
                    ui.separator();
                    ui::radio::program_card(ui, &p);
                }
            }
            ui.separator();
        }
        ui.horizontal(|ui| {
            ui.heading("Queue");
            ui.label(RichText::new(format!("{} items", self.player.queue.len())).weak());
        });
        let mut action: Option<(usize, i32)> = None;
        egui::ScrollArea::vertical().show(ui, |ui| {
            for (i, s) in self.player.queue.iter().enumerate() {
                let cur = i == self.player.index;
                ui.horizontal(|ui| {
                    let label = RichText::new(format!("{}  {}", if cur { "▶" } else { "  " }, s.title));
                    let r = ui.selectable_label(cur, if cur { label.strong() } else { label });
                    if r.double_clicked() {
                        action = Some((i, 0));
                    }
                    r.context_menu(|ui| {
                        if ui.button("Play").clicked() {
                            action = Some((i, 0));
                            ui.close();
                        }
                        if ui.button("Move up").clicked() {
                            action = Some((i, -1));
                            ui.close();
                        }
                        if ui.button("Move down").clicked() {
                            action = Some((i, 1));
                            ui.close();
                        }
                        if ui.button("Remove").clicked() {
                            action = Some((i, 9));
                            ui.close();
                        }
                    });
                });
            }
        });
        match action {
            Some((i, 0)) => {
                self.player.index = i;
                let q = self.player.queue.clone();
                self.play(q, i);
            }
            Some((i, -1)) if i > 0 => self.player.move_in_queue(i, i - 1),
            Some((i, 1)) => self.player.move_in_queue(i, i + 1),
            Some((i, 9)) => self.player.remove_from_queue(&self.db, i),
            _ => {}
        }
    }

    fn eq_window(&mut self, ctx: &egui::Context) {
        let mut open = self.show_eq;
        let current = self.player.current().map(|c| c.eq_target()).unwrap_or(EqTarget::Music);
        egui::Window::new("Equalizer").open(&mut open).resizable(false).default_width(520.0).show(ctx, |ui| {
            let mut changed = false;
            changed |= ui.checkbox(&mut self.settings.eq_same_for_all, "One setting for everything").changed();
            if !self.settings.eq_same_for_all {
                ui.horizontal(|ui| {
                    for t in [EqTarget::Music, EqTarget::Radio, EqTarget::Podcasts] {
                        if ui.selectable_label(self.prefs.eq_target == t, format!("{}{}", t.label(), if t == current { " (playing)" } else { "" })).clicked() {
                            self.prefs.eq_target = t;
                        }
                    }
                });
            }
            let target = if self.settings.eq_same_for_all { current } else { self.prefs.eq_target };
            let s = self.settings.eq_for_mut(target);
            changed |= ui.checkbox(&mut s.enabled, "Equalizer on").changed();
            ui.add_enabled_ui(s.enabled, |ui| {
                // Max Bass card
                egui::Frame::group(ui.style()).show(ui, |ui| {
                    ui.horizontal(|ui| {
                        let mut mb = s.preset == "max-bass";
                        if ui.toggle_value(&mut mb, RichText::new("Max Bass").strong()).changed() {
                            s.preset = if mb { "max-bass".into() } else { "flat".into() };
                            changed = true;
                        }
                        ui.label(RichText::new("+12 dB at 30–100 Hz without crackle").weak());
                    });
                });
                egui::ComboBox::from_label("Preset")
                    .selected_text(dsp::preset(&s.preset).map(|p| p.label).unwrap_or("Custom"))
                    .show_ui(ui, |ui| {
                        for p in dsp::PRESETS {
                            if ui.selectable_label(s.preset == p.id, p.label).clicked() {
                                s.preset = p.id.into();
                                changed = true;
                            }
                        }
                        if ui.selectable_label(s.preset == "custom", "Custom").clicked() {
                            s.gains = s.band_gains().to_vec();
                            s.preset = "custom".into();
                            changed = true;
                        }
                    });
                let mut gains = s.band_gains();
                ui.horizontal(|ui| {
                    for (i, hz) in dsp::BANDS_HZ.iter().enumerate() {
                        ui.vertical(|ui| {
                            let r = ui.add(egui::Slider::new(&mut gains[i], dsp::BAND_MIN_DB..=dsp::BAND_MAX_DB).vertical().step_by(0.5).show_value(false));
                            if r.changed() {
                                changed = true;
                                s.preset = "custom".into();
                                s.gains = gains.to_vec();
                            }
                            ui.label(RichText::new(if *hz >= 1000.0 { format!("{}k", hz / 1000.0) } else { format!("{hz}") }).small());
                            ui.label(RichText::new(format!("{:+.0}", gains[i])).small().weak());
                        });
                    }
                });
                changed |= ui.add(egui::Slider::new(&mut s.loudness, 0.0..=12.0).text("Loudness boost (dB)")).changed();
                changed |= ui.checkbox(&mut s.prevent_clipping, "Prevent distortion (headroom + limiter)").changed();
                let plan = dsp::plan_gains(s);
                ui.label(RichText::new(format!("pre-amp {:.1} dB, limiter {:+.1} dB", plan.preamp_db, plan.limiter_db)).weak());
            });
            if changed {
                self.apply_eq();
                self.save_settings();
            }
        });
        self.show_eq = open;
    }

    fn toasts_ui(&mut self, ctx: &egui::Context) {
        if self.toasts.is_empty() {
            return;
        }
        let mut undo_idx = None;
        egui::Area::new(egui::Id::unique("toasts")).anchor(egui::Align2::CENTER_BOTTOM, [0.0, -96.0]).show(ctx, |ui| {
            for (i, t) in self.toasts.iter().enumerate().rev().take(3) {
                egui::Frame::popup(ui.style()).show(ui, |ui| {
                    ui.horizontal(|ui| {
                        ui.label(&t.text);
                        if t.undo.is_some() && ui.button(RichText::new("Undo").color(ui::accent(ui))).clicked() {
                            undo_idx = Some(i);
                        }
                    });
                });
            }
        });
        if let Some(i) = undo_idx {
            let mut t = self.toasts.remove(i);
            if let Some(u) = t.undo.take() {
                u(self);
            }
        }
        ctx.request_repaint_after(Duration::from_millis(500));
    }

    fn shortcuts(&mut self, ctx: &egui::Context) {
        if ctx.egui_wants_keyboard_input() {
            return;
        }
        let (space, next, prev) = ctx.input(|i| {
            (
                i.key_pressed(egui::Key::Space),
                i.modifiers.ctrl && i.key_pressed(egui::Key::ArrowRight),
                i.modifiers.ctrl && i.key_pressed(egui::Key::ArrowLeft),
            )
        });
        if space {
            self.player.toggle(&self.db);
        }
        if next {
            self.player.next(&self.db);
        }
        if prev {
            self.player.prev(&self.db);
        }
    }
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut egui::Ui, frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        self.init_media(frame);
        self.tick();
        self.refresh_tracks();
        self.shortcuts(&ctx);

        if !self.settings.setup_done {
            ui::settings::setup_screen(self, ui);
            return;
        }

        egui::Panel::bottom("player").show(ui, |ui| self.player_bar(ui));
        egui::Panel::left("nav").exact_size(170.0).resizable(false).show(ui, |ui| self.nav(ui));
        if self.show_queue {
            egui::Panel::right("queue").default_size(300.0).resizable(true).show(ui, |ui| self.queue_panel(ui));
        }
        egui::CentralPanel::default().show(ui, |ui| match self.tab {
            Tab::Music => ui::music::show(self, ui),
            Tab::Radio => ui::radio::show(self, ui),
            Tab::Podcasts => ui::podcasts::show(self, ui),
            Tab::Downloads => ui::downloads::show(self, ui),
            Tab::Files => ui::files::show(self, ui),
            Tab::Recordings => ui::recordings::show(self, ui),
            Tab::Settings => ui::settings::show(self, ui),
        });
        self.eq_window(&ctx);
        ui::radio::windows(self, &ctx);
        ui::podcasts::windows(self, &ctx);
        ui::music::windows(self, &ctx);
        self.toasts_ui(&ctx);

        // Keep time displays moving while playing or downloading.
        let st = self.player.engine.state();
        if matches!(st.status, Status::Playing | Status::Loading | Status::Buffering) || self.dl.busy() || self.scanning.is_some() || !self.recordings.is_empty() || matches!(st.status, Status::Error(_)) {
            ctx.request_repaint_after(Duration::from_millis(250));
        } else {
            ctx.request_repaint_after(Duration::from_secs(2));
        }
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        self.player.save_position(&self.db);
        self.settings.queue = self.player.queue.clone();
        self.settings.queue_index = self.player.index;
        self.settings.volume = self.player.volume;
        self.settings.speed = self.player.speed;
        self.settings.repeat = self.player.repeat.as_str().into();
        self.settings.rb_mirror = crate::radio::cached_mirror();
        self.settings.save();
        for r in &self.recordings {
            r.stop.store(true, std::sync::atomic::Ordering::SeqCst);
        }
        // Give recorders a moment to close their files and update the library.
        let until = Instant::now() + Duration::from_millis(1500);
        while Instant::now() < until && self.recordings.iter().any(|r| !r.finished.load(std::sync::atomic::Ordering::SeqCst)) {
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

// --------------------------------------------------------------- sources

/// Rebuilds URLs that must never be stored (Radiko: carries the key).
pub fn resolve(s: &Source, cfg: &(String, String)) -> Source {
    let mut s = s.clone();
    let r = Radiko::new(&cfg.0, &cfg.1);
    if let Some(id) = s.key.strip_prefix("radiko-tf:") {
        let parts: Vec<&str> = id.split(':').collect();
        if parts.len() == 3 {
            s.uri = r.timefree_url(parts[0], parts[1], parts[2]);
        }
    } else if let Some(id) = s.key.strip_prefix("radiko:") {
        s.uri = r.live_url(id);
    }
    s
}

pub fn track_source(t: &Track) -> Source {
    Source {
        key: format!("track:{}", t.path),
        title: t.display_title(),
        subtitle: format!("{} · {}", t.display_artist(), t.display_album()),
        uri: t.path.clone(),
        art: t.cover.clone(),
        kind: Kind::Track,
        live: false,
        duration: t.duration_ms.map(|d| d as f64 / 1000.0),
    }
}

pub fn station_source(s: &Station) -> Source {
    let detail: Vec<String> = [s.country.clone(), s.codec.clone(), if s.bitrate > 0 { format!("{} kbps", s.bitrate) } else { String::new() }]
        .into_iter()
        .filter(|x| !x.is_empty())
        .collect();
    Source {
        key: format!("station:{}", s.id),
        title: s.name.clone(),
        subtitle: if s.source == "custom" { "My station".into() } else { detail.join(" · ") },
        uri: s.stream_url.clone(),
        art: Some(s.favicon.clone()).filter(|f| !f.is_empty()),
        kind: Kind::Station,
        live: true,
        duration: None,
    }
}

pub fn radiko_source(st: &RadikoStation, now: Option<&Program>) -> Source {
    Source {
        key: format!("radiko:{}", st.id),
        title: st.name.clone(),
        subtitle: now.map(|p| p.title.clone()).unwrap_or_else(|| format!("Radiko · {}", st.area_id)),
        uri: String::new(),
        art: Some(st.logo.clone()).filter(|l| !l.is_empty()),
        kind: Kind::Radiko,
        live: true,
        duration: None,
    }
}

pub fn timefree_source(st: &RadikoStation, p: &Program) -> Source {
    Source {
        key: format!("radiko-tf:{}:{}:{}", st.id, p.ft, p.to),
        title: p.title.clone(),
        subtitle: format!("{} · {}", st.name, ui::radio::slot(p)),
        uri: String::new(),
        art: Some(if p.image.is_empty() { st.logo.clone() } else { p.image.clone() }).filter(|l| !l.is_empty()),
        kind: Kind::RadikoTimefree,
        live: false,
        duration: Some((p.ends_at - p.starts_at) as f64 / 1000.0),
    }
}

pub fn episode_source(e: &Episode, show: &Podcast) -> Source {
    let local = e.local_path.clone().filter(|p| Path::new(p).exists());
    Source {
        key: format!("episode:{}", e.id),
        title: e.title.clone(),
        subtitle: show.title.clone(),
        uri: local.unwrap_or_else(|| e.url.clone()),
        art: Some(show.artwork.clone()).filter(|a| !a.is_empty()),
        kind: Kind::Episode,
        live: false,
        duration: e.duration_ms.map(|d| d as f64 / 1000.0),
    }
}

pub fn file_source(db: &Db, p: &Path) -> Source {
    let ps = p.to_string_lossy().to_string();
    if let Some(t) = db.track_by_path(&ps) {
        return track_source(&t);
    }
    Source {
        key: format!("file:{ps}"),
        title: p.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default(),
        subtitle: p.parent().map(|d| d.to_string_lossy().to_string()).unwrap_or_default(),
        uri: ps,
        art: None,
        kind: Kind::File,
        live: false,
        duration: None,
    }
}

// ------------------------------------------------------------------ look

pub fn apply_theme(ctx: &egui::Context, s: &Settings) {
    let mut v = if s.dark_mode { egui::Visuals::dark() } else { egui::Visuals::light() };
    let rgb = Color32::from_rgb;
    if s.dark_mode {
        v.panel_fill = rgb(24, 22, 20);
        v.window_fill = rgb(32, 29, 26);
        v.extreme_bg_color = rgb(16, 15, 14);
        v.faint_bg_color = rgb(30, 28, 25);
        v.selection.bg_fill = rgb(122, 80, 24);
        v.selection.stroke.color = rgb(255, 244, 228);
        v.widgets.hovered.weak_bg_fill = rgb(48, 44, 39);
        v.override_text_color = Some(rgb(232, 226, 218));
        v.hyperlink_color = ui::ACCENT;
    } else {
        v.panel_fill = rgb(250, 247, 242);
        v.window_fill = rgb(255, 253, 250);
        v.extreme_bg_color = rgb(255, 255, 255);
        v.faint_bg_color = rgb(241, 236, 228);
        v.selection.bg_fill = rgb(255, 215, 156);
        v.selection.stroke.color = rgb(48, 34, 18);
        v.widgets.inactive.weak_bg_fill = rgb(236, 230, 221);
        v.widgets.inactive.bg_fill = rgb(236, 230, 221);
        v.widgets.hovered.weak_bg_fill = rgb(228, 220, 208);
        v.widgets.noninteractive.bg_stroke.color = rgb(222, 214, 203);
        v.override_text_color = Some(rgb(36, 30, 24));
        v.hyperlink_color = rgb(150, 70, 0);
    }
    ctx.set_visuals(v);
    ctx.all_styles_mut(|st| {
        st.animation_time = if s.animations { 0.083 } else { 0.0 };
        st.spacing.item_spacing = Vec2::new(8.0, 6.0);
        st.spacing.button_padding = Vec2::new(8.0, 4.0);
    });
}

/// Japanese station and show names need a CJK font; use the system's.
fn load_cjk_font(ctx: &egui::Context) {
    let candidates: Vec<PathBuf> = if cfg!(windows) {
        ["C:\\Windows\\Fonts\\YuGothM.ttc", "C:\\Windows\\Fonts\\meiryo.ttc", "C:\\Windows\\Fonts\\msgothic.ttc", "C:\\Windows\\Fonts\\malgun.ttf", "C:\\Windows\\Fonts\\msyh.ttc"]
            .iter()
            .map(PathBuf::from)
            .collect()
    } else {
        let mut v: Vec<PathBuf> = [
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
            "/usr/share/fonts/truetype/fonts-japanese-gothic.ttf",
        ]
        .iter()
        .map(PathBuf::from)
        .collect();
        // Any other Noto CJK file.
        for root in ["/usr/share/fonts", "/usr/local/share/fonts"] {
            for e in walkdir::WalkDir::new(root).max_depth(4).into_iter().flatten() {
                let n = e.file_name().to_string_lossy();
                if n.contains("CJK") && (n.ends_with(".ttc") || n.ends_with(".otf")) && n.contains("Regular") {
                    v.push(e.into_path());
                }
            }
        }
        v
    };
    if let Some(data) = candidates.iter().find_map(|p| std::fs::read(p).ok()) {
        ctx.add_font(egui::epaint::text::FontInsert::new(
            "cjk",
            egui::FontData::from_owned(data),
            vec![
                egui::epaint::text::InsertFontFamily { family: egui::FontFamily::Proportional, priority: egui::epaint::text::FontPriority::Lowest },
                egui::epaint::text::InsertFontFamily { family: egui::FontFamily::Monospace, priority: egui::epaint::text::FontPriority::Lowest },
            ],
        ));
    }
}
