//! The audio engine: one output stream (cpal) fed by one decoder thread per
//! loaded item. Decoded audio goes through resample → speed (WSOLA) → EQ
//! into a short ring buffer; volume is applied in the output callback.

pub mod dsp;
pub mod player;
pub mod source;

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use crossbeam_channel::{Receiver, Sender, unbounded};

use dsp::{EqPlan, Equalizer, Resampler, Stretcher};
use source::{Opened, SeekKind};

#[derive(Clone, Debug, PartialEq)]
pub enum Status {
    Idle,
    Loading,
    Playing,
    Paused,
    Buffering,
    Ended,
    Error(String),
}

#[derive(Clone, Debug)]
pub struct EngineState {
    pub status: Status,
    pub duration: Option<f64>,
    pub live: bool,
    pub info: String,
    pub icy: Option<String>,
    pub load_id: u64,
    /// True once audio of this load reached the speakers.
    pub started: bool,
}

struct Ring {
    buf: VecDeque<f32>,
}

struct Shared {
    ring: Mutex<Ring>,
    state: Mutex<EngineState>,
    paused: AtomicBool,
    volume: AtomicU32,
    speed: AtomicU32,
    eq: Mutex<EqPlan>,
    frames: AtomicU64,
    base: Mutex<f64>,
    generation: AtomicU64,
    eof: AtomicBool,
    underrun: AtomicBool,
    out_rate: AtomicU32,
    device_error: AtomicBool,
}

enum DecCmd {
    Seek(f64),
}

pub struct Engine {
    shared: Arc<Shared>,
    cmd: Option<Sender<DecCmd>>,
    uri: String,
    seek_kind: Arc<Mutex<SeekKind>>,
    icy: Arc<Mutex<Option<source::Shared<Option<String>>>>>,
}

fn f32_load(a: &AtomicU32) -> f32 {
    f32::from_bits(a.load(Ordering::Relaxed))
}
fn f32_store(a: &AtomicU32, v: f32) {
    a.store(v.to_bits(), Ordering::Relaxed)
}

impl Engine {
    pub fn new() -> Engine {
        let shared = Arc::new(Shared {
            ring: Mutex::new(Ring { buf: VecDeque::with_capacity(96000) }),
            state: Mutex::new(EngineState {
                status: Status::Idle,
                duration: None,
                live: false,
                info: String::new(),
                icy: None,
                load_id: 0,
                started: false,
            }),
            paused: AtomicBool::new(true),
            volume: AtomicU32::new(1.0f32.to_bits()),
            speed: AtomicU32::new(1.0f32.to_bits()),
            eq: Mutex::new(EqPlan::default()),
            frames: AtomicU64::new(0),
            base: Mutex::new(0.0),
            generation: AtomicU64::new(0),
            eof: AtomicBool::new(false),
            underrun: AtomicBool::new(false),
            out_rate: AtomicU32::new(48000),
            device_error: AtomicBool::new(false),
        });
        let s2 = shared.clone();
        std::thread::Builder::new().name("audio-out".into()).spawn(move || output_thread(s2)).ok();
        // Wait briefly for the device so the first load uses the right rate.
        for _ in 0..50 {
            if shared.out_rate.load(Ordering::Relaxed) != 48000 || shared.device_error.load(Ordering::Relaxed) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        Engine { shared, cmd: None, uri: String::new(), seek_kind: Arc::new(Mutex::new(SeekKind::None)), icy: Arc::new(Mutex::new(None)) }
    }

    pub fn state(&self) -> EngineState {
        let mut st = self.shared.state.lock().unwrap().clone();
        if let Some(t) = self.icy.lock().unwrap().as_ref() {
            st.icy = t.lock().unwrap().clone();
        }
        if st.status == Status::Playing && self.shared.underrun.load(Ordering::Relaxed) && !self.shared.eof.load(Ordering::Relaxed) {
            st.status = Status::Buffering;
        }
        if self.shared.eof.load(Ordering::Relaxed) && self.shared.ring.lock().unwrap().buf.is_empty() && st.status == Status::Playing {
            st.status = Status::Ended;
        }
        st
    }

    pub fn position(&self) -> f64 {
        let rate = self.shared.out_rate.load(Ordering::Relaxed) as f64;
        *self.shared.base.lock().unwrap() + self.shared.frames.load(Ordering::Relaxed) as f64 / rate * f32_load(&self.shared.speed) as f64
    }

    /// Loads `uri` and starts playing it (or stays paused) from `start`.
    pub fn load(&mut self, uri: &str, start: f64, play: bool) -> u64 {
        let generation = self.shared.generation.fetch_add(1, Ordering::SeqCst) + 1;
        self.cmd = None;
        self.uri = uri.to_string();
        self.shared.ring.lock().unwrap().buf.clear();
        self.shared.eof.store(false, Ordering::SeqCst);
        self.shared.frames.store(0, Ordering::SeqCst);
        *self.shared.base.lock().unwrap() = start;
        *self.icy.lock().unwrap() = None;
        {
            let mut st = self.shared.state.lock().unwrap();
            st.status = Status::Loading;
            st.duration = None;
            st.live = false;
            st.info.clear();
            st.icy = None;
            st.load_id = generation;
            st.started = false;
        }
        self.shared.paused.store(!play, Ordering::SeqCst);
        let (tx, rx) = unbounded();
        self.cmd = Some(tx);
        let shared = self.shared.clone();
        let uri = uri.to_string();
        let sk = self.seek_kind.clone();
        let icy = self.icy.clone();
        std::thread::Builder::new()
            .name("decoder".into())
            .spawn(move || decoder_thread(shared, generation, uri, start, play, rx, sk, icy))
            .ok();
        generation
    }

    pub fn play(&mut self) {
        self.shared.paused.store(false, Ordering::SeqCst);
        let mut st = self.shared.state.lock().unwrap();
        if st.status == Status::Paused {
            st.status = Status::Playing;
        }
    }

    pub fn pause(&mut self) {
        self.shared.paused.store(true, Ordering::SeqCst);
        let mut st = self.shared.state.lock().unwrap();
        if matches!(st.status, Status::Playing | Status::Buffering) {
            st.status = Status::Paused;
        }
    }

    pub fn stop(&mut self) {
        self.shared.generation.fetch_add(1, Ordering::SeqCst);
        self.cmd = None;
        self.shared.paused.store(true, Ordering::SeqCst);
        self.shared.ring.lock().unwrap().buf.clear();
        *self.icy.lock().unwrap() = None;
        let mut st = self.shared.state.lock().unwrap();
        st.status = Status::Idle;
        st.icy = None;
    }

    pub fn is_paused(&self) -> bool {
        self.shared.paused.load(Ordering::Relaxed)
    }

    pub fn can_seek(&self) -> bool {
        *self.seek_kind.lock().unwrap() != SeekKind::None
    }

    pub fn seek(&mut self, secs: f64) {
        if let Some(tx) = &self.cmd {
            let _ = tx.send(DecCmd::Seek(secs.max(0.0)));
        }
    }

    pub fn set_volume(&self, v: f32) {
        f32_store(&self.shared.volume, v.clamp(0.0, 1.5));
    }

    pub fn set_speed(&self, s: f32) {
        let pos = self.position();
        *self.shared.base.lock().unwrap() = pos;
        self.shared.frames.store(0, Ordering::SeqCst);
        f32_store(&self.shared.speed, s.clamp(0.5, 3.0));
    }

    pub fn set_eq(&self, plan: EqPlan) {
        *self.shared.eq.lock().unwrap() = plan;
    }

    pub fn uri(&self) -> &str {
        &self.uri
    }
}

fn set_status(shared: &Shared, generation: u64, s: Status) {
    if shared.generation.load(Ordering::SeqCst) == generation {
        shared.state.lock().unwrap().status = s;
    }
}

#[allow(clippy::too_many_arguments)]
fn decoder_thread(
    shared: Arc<Shared>,
    generation: u64,
    uri: String,
    start: f64,
    play: bool,
    rx: Receiver<DecCmd>,
    seek_kind: Arc<Mutex<SeekKind>>,
    icy_slot: Arc<Mutex<Option<source::Shared<Option<String>>>>>,
) {
    let alive = || shared.generation.load(Ordering::SeqCst) == generation;
    let stop = Arc::new(AtomicBool::new(false));
    // A watchdog flips `stop` when this load is replaced, so blocking reads end.
    {
        let (shared, stop) = (shared.clone(), stop.clone());
        std::thread::spawn(move || {
            while shared.generation.load(Ordering::SeqCst) == generation {
                std::thread::sleep(Duration::from_millis(100));
            }
            stop.store(true, Ordering::SeqCst);
        });
    }
    let mut o: Opened = match source::open(&uri, start, stop.clone()) {
        Ok(o) => o,
        Err(e) => {
            set_status(&shared, generation, Status::Error(e));
            return;
        }
    };
    if !alive() {
        return;
    }
    *seek_kind.lock().unwrap() = o.seek;
    *icy_slot.lock().unwrap() = o.icy_title.clone();
    {
        let mut st = shared.state.lock().unwrap();
        st.duration = o.duration;
        st.live = o.live;
        st.info = o.info.clone();
        st.status = if play { Status::Playing } else { Status::Paused };
    }
    *shared.base.lock().unwrap() = if o.seek == SeekKind::Reopen { o.base } else { start.min(o.duration.unwrap_or(f64::MAX)) };
    if o.live {
        *shared.base.lock().unwrap() = 0.0;
    }

    let out_rate = shared.out_rate.load(Ordering::Relaxed);
    let mut in_rate = o.sample_rate;
    let mut resampler = Resampler::new(in_rate, out_rate);
    let mut stretcher = Stretcher::new(out_rate);
    let mut eq = Equalizer::new(out_rate);
    let mut tmp: Vec<f32> = vec![];
    let mut stereo: Vec<f32> = vec![];
    let mut resampled: Vec<f32> = vec![];
    let mut stretched: Vec<f32> = vec![];
    let cap = out_rate as usize * 2 * 4 / 10; // 0.4 s
    let mut decode_errors = 0;

    while alive() {
        while let Ok(cmd) = rx.try_recv() {
            match cmd {
                DecCmd::Seek(t) => {
                    let t = o.duration.map(|d| t.min((d - 0.5).max(0.0))).unwrap_or(t);
                    let res = match o.seek {
                        SeekKind::Native => source::seek_native(&mut o, t).map(|_| t),
                        SeekKind::Reopen => match source::open(&uri, t, stop.clone()) {
                            Ok(n) => {
                                let dur = o.duration;
                                o = n;
                                o.duration = dur;
                                Ok(o.base)
                            }
                            Err(e) => Err(e),
                        },
                        SeekKind::None => Err("This stream can't seek".into()),
                    };
                    if let Ok(at) = res {
                        shared.ring.lock().unwrap().buf.clear();
                        *shared.base.lock().unwrap() = at;
                        shared.frames.store(0, Ordering::SeqCst);
                        shared.eof.store(false, Ordering::SeqCst);
                        stretcher.reset();
                        resampler = Resampler::new(in_rate, out_rate);
                        let mut st = shared.state.lock().unwrap();
                        if st.status == Status::Ended {
                            st.status = if shared.paused.load(Ordering::SeqCst) { Status::Paused } else { Status::Playing };
                        }
                    }
                }
            }
        }
        if shared.eof.load(Ordering::Relaxed) || shared.ring.lock().unwrap().buf.len() > cap {
            std::thread::sleep(Duration::from_millis(8));
            continue;
        }
        let packet = match o.format.next_packet() {
            Ok(Some(p)) => p,
            Ok(None) => {
                if o.live {
                    set_status(&shared, generation, Status::Error("The stream ended".into()));
                    return;
                }
                shared.eof.store(true, Ordering::SeqCst);
                continue;
            }
            Err(symphonia::core::errors::Error::ResetRequired) => {
                o.decoder.reset();
                continue;
            }
            Err(e) => {
                if o.live || stop.load(Ordering::Relaxed) {
                    if alive() {
                        set_status(&shared, generation, Status::Error(format!("Stream dropped ({e})")));
                    }
                    return;
                }
                shared.eof.store(true, Ordering::SeqCst);
                continue;
            }
        };
        if packet.track_id != o.track_id {
            continue;
        }
        let buf = match o.decoder.decode(&packet) {
            Ok(b) => b,
            Err(symphonia::core::errors::Error::DecodeError(_)) => {
                decode_errors += 1;
                if decode_errors > 200 {
                    set_status(&shared, generation, Status::Error("Too many decode errors".into()));
                    return;
                }
                continue;
            }
            Err(e) => {
                set_status(&shared, generation, Status::Error(format!("Decoder failed ({e})")));
                return;
            }
        };
        decode_errors = 0;
        let rate = buf.spec().rate();
        let ch = buf.spec().channels().count().max(1);
        if rate != in_rate && rate > 0 {
            in_rate = rate;
            resampler = Resampler::new(in_rate, out_rate);
        }
        tmp.resize(buf.samples_interleaved(), 0.0);
        buf.copy_to_slice_interleaved(&mut tmp[..]);
        stereo.clear();
        for fr in tmp.chunks_exact(ch) {
            if ch == 1 {
                stereo.push(fr[0]);
                stereo.push(fr[0]);
            } else {
                stereo.push(fr[0]);
                stereo.push(fr[1]);
            }
        }
        resampled.clear();
        resampler.process(&stereo, &mut resampled);
        stretched.clear();
        stretcher.set_speed(f32_load(&shared.speed));
        stretcher.process(&resampled, &mut stretched);
        eq.set_plan(&shared.eq.lock().unwrap());
        eq.process(&mut stretched);
        if !alive() {
            return;
        }
        shared.ring.lock().unwrap().buf.extend(stretched.iter().copied());
    }
}

fn output_thread(shared: Arc<Shared>) {
    loop {
        shared.device_error.store(false, Ordering::SeqCst);
        match build_stream(shared.clone()) {
            Ok(stream) => {
                let _ = stream.play();
                while !shared.device_error.load(Ordering::SeqCst) {
                    std::thread::sleep(Duration::from_millis(250));
                }
                drop(stream);
            }
            Err(e) => {
                eprintln!("audio output: {e}");
                shared.device_error.store(true, Ordering::SeqCst);
            }
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn build_stream(shared: Arc<Shared>) -> Result<cpal::Stream, String> {
    let host = cpal::default_host();
    let device = host.default_output_device().ok_or("No audio output device")?;
    let config = device.default_output_config().map_err(|e| e.to_string())?;
    let fmt = config.sample_format();
    let cfg: cpal::StreamConfig = config.into();
    let old = shared.out_rate.swap(cfg.sample_rate, Ordering::SeqCst);
    if old != cfg.sample_rate {
        // Already-processed audio is at the old rate; drop it.
        shared.ring.lock().unwrap().buf.clear();
    }
    use cpal::SampleFormat as F;
    match fmt {
        F::F32 => run::<f32>(&device, cfg, shared),
        F::I16 => run::<i16>(&device, cfg, shared),
        F::U16 => run::<u16>(&device, cfg, shared),
        F::I32 => run::<i32>(&device, cfg, shared),
        F::F64 => run::<f64>(&device, cfg, shared),
        other => Err(format!("Unsupported output format {other}")),
    }
}

fn run<T>(device: &cpal::Device, cfg: cpal::StreamConfig, shared: Arc<Shared>) -> Result<cpal::Stream, String>
where
    T: cpal::SizedSample + cpal::FromSample<f32>,
{
    let channels = cfg.channels as usize;
    let s_err = shared.clone();
    device
        .build_output_stream(
            cfg,
            move |data: &mut [T], _: &cpal::OutputCallbackInfo| {
                let paused = shared.paused.load(Ordering::Relaxed);
                let vol = f32_load(&shared.volume);
                let mut ring = shared.ring.lock().unwrap();
                let mut frames = 0u64;
                let mut short = false;
                for fr in data.chunks_mut(channels) {
                    let (l, r) = if paused {
                        (0.0, 0.0)
                    } else if ring.buf.len() >= 2 {
                        frames += 1;
                        (ring.buf.pop_front().unwrap(), ring.buf.pop_front().unwrap())
                    } else {
                        short = true;
                        (0.0, 0.0)
                    };
                    let (l, r) = (l * vol, r * vol);
                    for (i, s) in fr.iter_mut().enumerate() {
                        let v = match (channels, i) {
                            (1, _) => (l + r) * 0.5,
                            (_, 0) => l,
                            (_, 1) => r,
                            _ => 0.0,
                        };
                        *s = T::from_sample(v);
                    }
                }
                drop(ring);
                if frames > 0 {
                    shared.frames.fetch_add(frames, Ordering::Relaxed);
                    let mut st = shared.state.lock().unwrap();
                    st.started = true;
                }
                shared.underrun.store(short && !paused, Ordering::Relaxed);
            },
            move |e| {
                eprintln!("audio stream error: {e}");
                s_err.device_error.store(true, Ordering::SeqCst);
            },
            None,
        )
        .map_err(|e| e.to_string())
}
