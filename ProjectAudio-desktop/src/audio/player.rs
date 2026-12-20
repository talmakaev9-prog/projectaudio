//! The queue around the engine: Next/Previous, repeat, shuffle, sleep timer,
//! saved positions, live reconnect and skipping dead stations.

use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};

use super::dsp::EqTarget;
use super::{Engine, Status};
use crate::db::Db;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Kind {
    Track,
    Station,
    Radiko,
    RadikoTimefree,
    Episode,
    File,
    Recording,
}

/// Something playable. Radiko URLs are never stored: `uri` is rebuilt from
/// the key on every play (see `App::resolve`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Source {
    /// track:/path, station:12, radiko:TBS, radiko-tf:TBS:ft:to, episode:34, file:/path
    pub key: String,
    pub title: String,
    pub subtitle: String,
    pub uri: String,
    pub art: Option<String>,
    pub kind: Kind,
    pub live: bool,
    pub duration: Option<f64>,
}

impl Source {
    pub fn eq_target(&self) -> EqTarget {
        match self.kind {
            Kind::Station | Kind::Radiko | Kind::RadikoTimefree => EqTarget::Radio,
            Kind::Episode => EqTarget::Podcasts,
            _ => EqTarget::Music,
        }
    }

    /// Episodes and long files resume where you left off.
    pub fn resumes(&self) -> bool {
        !self.live && (self.kind == Kind::Episode || self.kind == Kind::RadikoTimefree || self.duration.unwrap_or(0.0) >= 20.0 * 60.0)
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Repeat {
    Off,
    All,
    One,
}

impl Repeat {
    pub fn from_str(s: &str) -> Repeat {
        match s {
            "all" => Repeat::All,
            "one" => Repeat::One,
            _ => Repeat::Off,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            Repeat::Off => "off",
            Repeat::All => "all",
            Repeat::One => "one",
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Sleep {
    Off,
    At(Instant),
    EndOfItem,
}

pub struct Player {
    pub engine: Engine,
    pub queue: Vec<Source>,
    pub index: usize,
    pub repeat: Repeat,
    pub sleep: Sleep,
    pub speed: f32,
    pub volume: f32,
    pub muted: bool,
    /// Messages for the UI (errors, "Skipped 2 stations").
    pub notices: Vec<String>,
    load_id: u64,
    last_save: Instant,
    reconnects: u32,
    reconnect_at: Option<Instant>,
    /// Direction of the last Next/Previous, for skipping dead stations.
    skip_dir: i32,
    skipped: u32,
    counted: bool,
    pub resolver: Box<dyn Fn(&Source) -> Source>,
}

impl Player {
    pub fn new(engine: Engine) -> Player {
        Player {
            engine,
            queue: vec![],
            index: 0,
            repeat: Repeat::Off,
            sleep: Sleep::Off,
            speed: 1.0,
            volume: 0.8,
            muted: false,
            notices: vec![],
            load_id: 0,
            last_save: Instant::now(),
            reconnects: 0,
            reconnect_at: None,
            skip_dir: 0,
            skipped: 0,
            counted: false,
            resolver: Box::new(|s| s.clone()),
        }
    }

    pub fn current(&self) -> Option<&Source> {
        self.queue.get(self.index)
    }

    pub fn set_queue(&mut self, db: &Db, sources: Vec<Source>, index: usize) {
        self.save_position(db);
        self.queue = sources;
        self.index = index.min(self.queue.len().saturating_sub(1));
        self.skip_dir = 0;
        self.skipped = 0;
        self.play_index(db, true, None);
    }

    /// Restores a saved queue, paused.
    pub fn restore(&mut self, db: &Db, sources: Vec<Source>, index: usize, position: f64) {
        if sources.is_empty() {
            return;
        }
        self.queue = sources;
        self.index = index.min(self.queue.len() - 1);
        let live = self.queue[self.index].live;
        if !live {
            self.play_index(db, false, Some(position));
        }
    }

    pub fn play_next_in_queue(&mut self, items: Vec<Source>) {
        let at = (self.index + 1).min(self.queue.len());
        for (i, s) in items.into_iter().enumerate() {
            self.queue.insert(at + i, s);
        }
    }

    pub fn add_to_queue(&mut self, items: Vec<Source>) {
        self.queue.extend(items);
    }

    pub fn remove_from_queue(&mut self, db: &Db, i: usize) {
        if i >= self.queue.len() {
            return;
        }
        self.queue.remove(i);
        if self.queue.is_empty() {
            self.engine.stop();
            self.index = 0;
        } else if i < self.index {
            self.index -= 1;
        } else if i == self.index {
            self.index = self.index.min(self.queue.len() - 1);
            self.play_index(db, !self.engine.is_paused(), None);
        }
    }

    pub fn move_in_queue(&mut self, from: usize, to: usize) {
        if from >= self.queue.len() || to >= self.queue.len() {
            return;
        }
        let item = self.queue.remove(from);
        self.queue.insert(to, item);
        if self.index == from {
            self.index = to;
        } else if from < self.index && to >= self.index {
            self.index -= 1;
        } else if from > self.index && to <= self.index {
            self.index += 1;
        }
    }

    /// Shuffles everything after the current item.
    pub fn shuffle_upcoming(&mut self) {
        use rand::seq::SliceRandom;
        if self.index + 1 < self.queue.len() {
            self.queue[self.index + 1..].shuffle(&mut rand::rng());
        }
    }

    pub fn clear_queue(&mut self) {
        self.engine.stop();
        self.queue.clear();
        self.index = 0;
    }

    fn play_index(&mut self, db: &Db, play: bool, start: Option<f64>) {
        let Some(src) = self.queue.get(self.index).cloned() else {
            return;
        };
        let src = (self.resolver)(&src);
        self.queue[self.index] = src.clone();
        let start = start.unwrap_or_else(|| if src.resumes() { db.position(&src.key).unwrap_or(0.0) } else { 0.0 });
        // Near the end? Start over.
        let start = match src.duration {
            Some(d) if start > d - 5.0 => 0.0,
            _ => start,
        };
        self.load_id = self.engine.load(&src.uri, start, play);
        self.engine.set_speed(if src.live { 1.0 } else { self.speed });
        self.reconnect_at = None;
        self.counted = false;
    }

    pub fn toggle(&mut self, db: &Db) {
        let st = self.engine.state();
        match st.status {
            Status::Idle | Status::Ended | Status::Error(_) => {
                if !self.queue.is_empty() {
                    self.play_index(db, true, None)
                }
            }
            Status::Paused if st.live => {
                // Live audio doesn't wait: reconnect at the live edge.
                self.play_index(db, true, None)
            }
            Status::Paused => self.engine.play(),
            _ => {
                self.save_position(db);
                self.engine.pause()
            }
        }
    }

    pub fn has_next(&self) -> bool {
        if self.queue.is_empty() {
            return false;
        }
        let live = self.current().map(|s| s.live).unwrap_or(false);
        self.index + 1 < self.queue.len() || self.repeat == Repeat::All || (live && self.queue.len() > 1)
    }

    pub fn has_prev(&self) -> bool {
        let live = self.current().map(|s| s.live).unwrap_or(false);
        self.index > 0 || self.repeat == Repeat::All || (live && self.queue.len() > 1) || self.engine.position() > 3.0
    }

    pub fn next(&mut self, db: &Db) {
        self.skip_dir = 1;
        self.skipped = 0;
        self.step(db, 1);
    }

    pub fn prev(&mut self, db: &Db) {
        let live = self.current().map(|s| s.live).unwrap_or(false);
        if !live && self.engine.position() > 3.0 {
            self.engine.seek(0.0);
            return;
        }
        self.skip_dir = -1;
        self.skipped = 0;
        self.step(db, -1);
    }

    fn step(&mut self, db: &Db, dir: i32) {
        if self.queue.is_empty() {
            return;
        }
        self.save_position(db);
        let n = self.queue.len() as i32;
        let live = self.current().map(|s| s.live).unwrap_or(false);
        let mut i = self.index as i32 + dir;
        if i < 0 || i >= n {
            if self.repeat == Repeat::All || live {
                i = (i + n) % n;
            } else {
                return;
            }
        }
        self.index = i as usize;
        self.play_index(db, true, None);
    }

    pub fn seek(&mut self, secs: f64) {
        self.engine.seek(secs);
    }

    pub fn skip_by(&mut self, delta: f64) {
        let p = (self.engine.position() + delta).max(0.0);
        self.engine.seek(p);
    }

    pub fn set_speed(&mut self, s: f32) {
        self.speed = s.clamp(0.5, 3.0);
        if !self.current().map(|c| c.live).unwrap_or(false) {
            self.engine.set_speed(self.speed);
        }
    }

    pub fn apply_volume(&self) {
        self.engine.set_volume(if self.muted { 0.0 } else { self.volume });
    }

    pub fn save_position(&self, db: &Db) {
        if let Some(src) = self.current() {
            if src.resumes() && self.engine.state().load_id == self.load_id {
                db.save_position(&src.key, self.engine.position());
            }
        }
    }

    /// Call often (every frame is fine).
    pub fn tick(&mut self, db: &Db) {
        let st = self.engine.state();
        if st.load_id != self.load_id {
            return;
        }
        if let Sleep::At(t) = self.sleep {
            if Instant::now() >= t {
                self.sleep = Sleep::Off;
                self.save_position(db);
                self.engine.pause();
                self.notices.push("Sleep timer: paused".into());
            }
        }
        if self.last_save.elapsed() > Duration::from_secs(5) {
            self.last_save = Instant::now();
            if st.status == Status::Playing {
                self.save_position(db);
            }
        }
        if st.started && !self.counted {
            self.counted = true;
            self.reconnects = 0;
            if self.skipped > 0 {
                self.notices.push(format!("Skipped {} station{} that didn't respond", self.skipped, if self.skipped == 1 { "" } else { "s" }));
                self.skipped = 0;
            }
            if let Some(src) = self.current() {
                if src.kind == Kind::Track {
                    db.mark_played(src.key.trim_start_matches("track:"));
                }
            }
        }
        match st.status {
            Status::Ended => {
                if let Some(src) = self.current().cloned() {
                    if src.resumes() {
                        db.save_position(&src.key, 0.0);
                    }
                    if src.kind == Kind::Episode {
                        if let Some(id) = src.key.strip_prefix("episode:").and_then(|s| s.parse().ok()) {
                            db.set_completed(id, true);
                        }
                    }
                }
                if self.sleep == Sleep::EndOfItem {
                    self.sleep = Sleep::Off;
                    self.engine.stop();
                    return;
                }
                if self.repeat == Repeat::One {
                    self.play_index(db, true, Some(0.0));
                } else if self.index + 1 < self.queue.len() {
                    self.index += 1;
                    self.play_index(db, true, Some(0.0));
                } else if self.repeat == Repeat::All && !self.queue.is_empty() {
                    self.index = 0;
                    self.play_index(db, true, Some(0.0));
                } else {
                    self.engine.stop();
                }
            }
            Status::Error(ref e) => {
                let live = self.current().map(|s| s.live).unwrap_or(false);
                if live && !st.started && self.skip_dir != 0 && (self.skipped as usize) + 1 < self.queue.len() {
                    // A station that doesn't answer: try the next one in the same direction.
                    self.skipped += 1;
                    let d = self.skip_dir;
                    self.step(db, d);
                } else if live && st.started && self.reconnects < 5 {
                    match self.reconnect_at {
                        None => {
                            self.reconnects += 1;
                            let wait = 1u64 << self.reconnects.min(4);
                            self.reconnect_at = Some(Instant::now() + Duration::from_secs(wait));
                        }
                        Some(t) if Instant::now() >= t => {
                            let n = self.reconnects;
                            self.play_index(db, true, None);
                            self.reconnects = n;
                        }
                        _ => {}
                    }
                } else if self.reconnect_at.is_none() && !e.is_empty() {
                    self.notices.push(format!("Could not play: {e}"));
                    self.reconnect_at = Some(Instant::now() + Duration::from_secs(3600 * 24 * 365));
                    if self.skipped > 0 {
                        self.skipped = 0;
                    }
                }
            }
            _ => {}
        }
    }

    pub fn is_reconnecting(&self) -> bool {
        matches!(self.engine.state().status, Status::Error(_)) && self.reconnects > 0 && self.reconnects < 5 && self.reconnect_at.is_some()
    }

    /// Retry after an error.
    pub fn retry(&mut self, db: &Db) {
        self.reconnects = 0;
        self.play_index(db, true, None);
    }
}
