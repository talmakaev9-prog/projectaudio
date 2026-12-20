//! Signal processing: equalizer (presets, Max Bass headroom plan, biquads),
//! limiter, resampler and a pitch-preserving time stretcher for speed.

use serde::{Deserialize, Serialize};

pub const BANDS_HZ: [f32; 10] = [31.0, 62.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0];
pub const BAND_MIN_DB: f32 = -15.0;
pub const BAND_MAX_DB: f32 = 15.0;
/// Make-up gain is half the pre-amp cut, at most this much.
pub const MAX_MAKEUP_DB: f32 = 6.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EqTarget {
    Music,
    Radio,
    Podcasts,
}

impl EqTarget {
    pub fn label(self) -> &'static str {
        match self {
            EqTarget::Music => "Music",
            EqTarget::Radio => "Radio",
            EqTarget::Podcasts => "Podcasts",
        }
    }
}

pub struct EqPreset {
    pub id: &'static str,
    pub label: &'static str,
    pub points: &'static [(f32, f32)],
}

impl EqPreset {
    /// Gain at `hz`, interpolated on a log-frequency scale.
    pub fn gain_at(&self, hz: f32) -> f32 {
        let p = self.points;
        if p.is_empty() {
            return 0.0;
        }
        if hz <= p[0].0 {
            return p[0].1;
        }
        if hz >= p[p.len() - 1].0 {
            return p[p.len() - 1].1;
        }
        for i in 1..p.len() {
            let (f1, g1) = p[i];
            if hz > f1 {
                continue;
            }
            let (f0, g0) = p[i - 1];
            let t = (hz.ln() - f0.ln()) / (f1.ln() - f0.ln());
            return g0 + (g1 - g0) * t;
        }
        p[p.len() - 1].1
    }
}

pub const PRESETS: &[EqPreset] = &[
    EqPreset { id: "flat", label: "Flat", points: &[(60.0, 0.0), (16000.0, 0.0)] },
    EqPreset {
        id: "max-bass",
        label: "Max Bass",
        points: &[(30.0, 12.0), (60.0, 12.0), (100.0, 10.0), (150.0, 7.0), (250.0, 3.0), (400.0, 0.0), (1000.0, -1.0), (4000.0, 0.0), (16000.0, 0.0)],
    },
    EqPreset { id: "bass", label: "Bass boost", points: &[(60.0, 6.0), (150.0, 4.0), (400.0, 1.0), (1000.0, 0.0), (16000.0, 0.0)] },
    EqPreset { id: "less-bass", label: "Less bass", points: &[(60.0, -6.0), (150.0, -4.0), (400.0, -1.0), (1000.0, 0.0), (16000.0, 0.0)] },
    EqPreset { id: "treble", label: "Treble boost", points: &[(60.0, 0.0), (2000.0, 0.0), (5000.0, 3.0), (10000.0, 5.0), (16000.0, 6.0)] },
    EqPreset { id: "voice", label: "Voice", points: &[(60.0, -4.0), (200.0, -2.0), (1000.0, 2.0), (3000.0, 4.0), (8000.0, 2.0), (16000.0, 0.0)] },
    EqPreset { id: "rock", label: "Rock", points: &[(60.0, 5.0), (200.0, 3.0), (800.0, -1.0), (2500.0, 2.0), (8000.0, 4.0), (16000.0, 4.0)] },
    EqPreset { id: "pop", label: "Pop", points: &[(60.0, -1.0), (250.0, 2.0), (1000.0, 4.0), (4000.0, 2.0), (16000.0, -1.0)] },
    EqPreset { id: "jazz", label: "Jazz", points: &[(60.0, 3.0), (250.0, 2.0), (1000.0, -1.0), (4000.0, 2.0), (16000.0, 3.0)] },
    EqPreset { id: "classical", label: "Classical", points: &[(60.0, 4.0), (250.0, 2.0), (1000.0, 0.0), (4000.0, 2.0), (16000.0, 4.0)] },
    EqPreset { id: "electronic", label: "Electronic", points: &[(60.0, 5.0), (250.0, 3.0), (1000.0, 0.0), (4000.0, 2.0), (10000.0, 4.0), (16000.0, 5.0)] },
];

pub fn preset(id: &str) -> Option<&'static EqPreset> {
    PRESETS.iter().find(|p| p.id == id)
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct EqSettings {
    pub enabled: bool,
    /// Preset id or "custom" (then `gains` holds one dB value per band).
    pub preset: String,
    pub gains: Vec<f32>,
    /// Loudness boost in dB (0 = off).
    pub loudness: f32,
    pub prevent_clipping: bool,
}

impl Default for EqSettings {
    fn default() -> Self {
        EqSettings { enabled: false, preset: "flat".into(), gains: vec![], loudness: 0.0, prevent_clipping: true }
    }
}

impl EqSettings {
    pub fn is_max_bass(&self) -> bool {
        self.enabled && self.preset == "max-bass"
    }

    pub fn band_gains(&self) -> [f32; 10] {
        let mut out = [0.0; 10];
        for (i, hz) in BANDS_HZ.iter().enumerate() {
            out[i] = if self.preset == "custom" {
                self.gains.get(i).copied().unwrap_or(0.0)
            } else {
                preset(&self.preset).unwrap_or(&PRESETS[0]).gain_at(*hz)
            };
        }
        out
    }
}

/// What the DSP applies for one setting.
#[derive(Clone, Debug, PartialEq)]
pub struct EqPlan {
    pub enabled: bool,
    pub bands: [f32; 10],
    pub preamp_db: f32,
    pub limiter_db: f32,
}

impl Default for EqPlan {
    fn default() -> Self {
        EqPlan { enabled: false, bands: [0.0; 10], preamp_db: 0.0, limiter_db: 0.0 }
    }
}

/// Gain staging: with prevent_clipping the whole curve moves down by its
/// highest boost (so no band gains), and half of that comes back as limiter
/// make-up, plus the user's loudness boost.
pub fn plan_gains(s: &EqSettings) -> EqPlan {
    let raw = s.band_gains();
    let peak = raw.iter().fold(0.0f32, |m, g| m.max(*g));
    let preamp = if s.prevent_clipping { -peak } else { 0.0 };
    let makeup = if s.prevent_clipping { (peak / 2.0).min(MAX_MAKEUP_DB) } else { 0.0 };
    let mut bands = [0.0; 10];
    for i in 0..10 {
        bands[i] = (raw[i] + preamp).clamp(BAND_MIN_DB, BAND_MAX_DB);
    }
    // The pre-amp is already folded into `bands`; preamp_db is for display.
    EqPlan { enabled: s.enabled, bands, preamp_db: preamp, limiter_db: (s.loudness + makeup).max(0.0) }
}

#[derive(Clone, Copy, Default)]
struct Biquad {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z: [[f32; 2]; 2],
}

impl Biquad {
    /// RBJ peaking filter (low/high shelf at the ends).
    fn new(kind: u8, fs: f32, f0: f32, db: f32) -> Biquad {
        let a = 10f32.powf(db / 40.0);
        let w0 = 2.0 * std::f32::consts::PI * (f0.min(fs * 0.45)) / fs;
        let (sn, cs) = w0.sin_cos();
        let q = 1.1f32;
        let alpha = sn / (2.0 * q);
        let (b0, b1, b2, a0, a1, a2) = match kind {
            0 => {
                // low shelf
                let s2a = 2.0 * a.sqrt() * alpha;
                (
                    a * ((a + 1.0) - (a - 1.0) * cs + s2a),
                    2.0 * a * ((a - 1.0) - (a + 1.0) * cs),
                    a * ((a + 1.0) - (a - 1.0) * cs - s2a),
                    (a + 1.0) + (a - 1.0) * cs + s2a,
                    -2.0 * ((a - 1.0) + (a + 1.0) * cs),
                    (a + 1.0) + (a - 1.0) * cs - s2a,
                )
            }
            2 => {
                // high shelf
                let s2a = 2.0 * a.sqrt() * alpha;
                (
                    a * ((a + 1.0) + (a - 1.0) * cs + s2a),
                    -2.0 * a * ((a - 1.0) + (a + 1.0) * cs),
                    a * ((a + 1.0) + (a - 1.0) * cs - s2a),
                    (a + 1.0) - (a - 1.0) * cs + s2a,
                    2.0 * ((a - 1.0) - (a + 1.0) * cs),
                    (a + 1.0) - (a - 1.0) * cs - s2a,
                )
            }
            _ => (1.0 + alpha * a, -2.0 * cs, 1.0 - alpha * a, 1.0 + alpha / a, -2.0 * cs, 1.0 - alpha / a),
        };
        Biquad { b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0, z: [[0.0; 2]; 2] }
    }

    #[inline]
    fn run(&mut self, ch: usize, x: f32) -> f32 {
        let z = &mut self.z[ch];
        let y = self.b0 * x + z[0];
        z[0] = self.b1 * x - self.a1 * y + z[1];
        z[1] = self.b2 * x - self.a2 * y;
        y
    }
}

/// Stereo equalizer + limiter at one sample rate.
pub struct Equalizer {
    fs: f32,
    plan: EqPlan,
    filters: Vec<Biquad>,
    makeup: f32,
}

impl Equalizer {
    pub fn new(fs: u32) -> Self {
        Equalizer { fs: fs as f32, plan: EqPlan::default(), filters: vec![], makeup: 1.0 }
    }

    pub fn set_plan(&mut self, plan: &EqPlan) {
        if *plan == self.plan {
            return;
        }
        self.plan = plan.clone();
        self.filters = BANDS_HZ
            .iter()
            .zip(plan.bands.iter())
            .enumerate()
            .filter(|(_, (_, g))| g.abs() > 0.05)
            .map(|(i, (hz, g))| Biquad::new(if i == 0 { 0 } else if i == 9 { 2 } else { 1 }, self.fs, *hz, *g))
            .collect();
        self.makeup = 10f32.powf(plan.limiter_db / 20.0);
    }

    /// Processes interleaved stereo in place.
    pub fn process(&mut self, buf: &mut [f32]) {
        if !self.plan.enabled {
            return;
        }
        for fr in buf.chunks_exact_mut(2) {
            for ch in 0..2 {
                let mut x = fr[ch];
                for f in self.filters.iter_mut() {
                    x = f.run(ch, x);
                }
                fr[ch] = limit(x * self.makeup);
            }
        }
    }
}

/// Soft knee limiter: transparent below 0.8, never past 1.0.
#[inline]
pub fn limit(x: f32) -> f32 {
    let a = x.abs();
    if a <= 0.8 {
        x
    } else {
        let over = a - 0.8;
        let y = 0.8 + 0.2 * (over / 0.2).tanh();
        y.copysign(x)
    }
}

/// Cubic (Catmull-Rom) resampler for interleaved stereo.
pub struct Resampler {
    ratio: f64, // input frames per output frame
    pos: f64,
    hist: Vec<[f32; 2]>,
}

impl Resampler {
    pub fn new(from: u32, to: u32) -> Self {
        Resampler { ratio: from as f64 / to as f64, pos: 1.0, hist: vec![[0.0; 2]; 3] }
    }

    pub fn is_identity(&self) -> bool {
        (self.ratio - 1.0).abs() < 1e-9
    }

    pub fn process(&mut self, input: &[f32], out: &mut Vec<f32>) {
        if self.is_identity() {
            out.extend_from_slice(input);
            return;
        }
        // Work buffer: 3 frames of history + new frames.
        let mut frames: Vec<[f32; 2]> = std::mem::take(&mut self.hist);
        frames.extend(input.chunks_exact(2).map(|c| [c[0], c[1]]));
        let n = frames.len();
        while self.pos + 2.0 < n as f64 {
            let i = self.pos.floor() as usize;
            let t = (self.pos - i as f64) as f32;
            let (p0, p1, p2, p3) = (frames[i - 1], frames[i], frames[i + 1], frames[i + 2]);
            for ch in 0..2 {
                let (a, b, c, d) = (p0[ch], p1[ch], p2[ch], p3[ch]);
                let v = b + 0.5 * t * (c - a + t * (2.0 * a - 5.0 * b + 4.0 * c - d + t * (3.0 * (b - c) + d - a)));
                out.push(v);
            }
            self.pos += self.ratio;
        }
        // Keep the last 3 frames (and shift pos accordingly).
        let keep_from = n.saturating_sub(3);
        self.pos -= keep_from as f64;
        self.hist = frames[keep_from..].to_vec();
    }
}

/// WSOLA time stretcher: changes speed without changing pitch.
pub struct Stretcher {
    speed: f32,
    n: usize,
    hs: usize,
    delta: usize,
    window: Vec<f32>,
    input: Vec<[f32; 2]>,
    in_pos: f64,
    prev: Option<usize>,
    ola: Vec<[f32; 2]>,
}

impl Stretcher {
    pub fn new(sample_rate: u32) -> Self {
        let n = ((sample_rate as usize) / 24).next_power_of_two().max(512); // ~40 ms
        let window = (0..n).map(|i| 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / n as f32).cos()).collect();
        Stretcher { speed: 1.0, n, hs: n / 2, delta: n / 4, window, input: vec![], in_pos: 0.0, prev: None, ola: vec![[0.0; 2]; n] }
    }

    pub fn set_speed(&mut self, s: f32) {
        self.speed = s.clamp(0.5, 3.0);
    }

    pub fn reset(&mut self) {
        self.input.clear();
        self.in_pos = 0.0;
        self.prev = None;
        self.ola = vec![[0.0; 2]; self.n];
    }

    pub fn process(&mut self, input: &[f32], out: &mut Vec<f32>) {
        if (self.speed - 1.0).abs() < 0.01 && self.prev.is_none() {
            out.extend_from_slice(input);
            return;
        }
        self.input.extend(input.chunks_exact(2).map(|c| [c[0], c[1]]));
        let (n, hs, delta) = (self.n, self.hs, self.delta);
        let ha = hs as f64 * self.speed as f64;
        loop {
            let ta = self.in_pos as usize;
            if ta + n + 2 * delta + hs >= self.input.len() {
                break;
            }
            // Best offset k so the new frame lines up with the natural continuation.
            let best = match self.prev {
                None => delta,
                Some(p) => {
                    let nat = p + hs;
                    let mut best_k = delta;
                    let mut best_c = f32::MIN;
                    let mut k = 0;
                    while k <= 2 * delta {
                        let mut c = 0.0f32;
                        let mut j = 0;
                        while j < n / 2 {
                            let a = self.input[ta + k + j];
                            let b = self.input[nat + j];
                            c += (a[0] + a[1]) * (b[0] + b[1]);
                            j += 4;
                        }
                        if c > best_c {
                            best_c = c;
                            best_k = k;
                        }
                        k += 2;
                    }
                    best_k
                }
            };
            let start = ta + best;
            for j in 0..n {
                let w = self.window[j];
                let s = self.input[start + j];
                self.ola[j][0] += s[0] * w;
                self.ola[j][1] += s[1] * w;
            }
            // First hs frames are final.
            for fr in self.ola.drain(..hs) {
                out.push(fr[0]);
                out.push(fr[1]);
            }
            self.ola.extend(std::iter::repeat([0.0; 2]).take(hs));
            self.prev = Some(start);
            self.in_pos += ha;
            // Drop consumed input.
            let drop = (self.in_pos as usize).min(start);
            if drop > 4 * n {
                self.input.drain(..drop);
                self.in_pos -= drop as f64;
                self.prev = Some(start - drop);
            }
        }
        if (self.speed - 1.0).abs() < 0.01 && self.input.len() < 8 * n {
            // Back at normal speed: stay in WSOLA (smooth) – cheap enough.
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn max_bass_plan_has_headroom() {
        let s = EqSettings { enabled: true, preset: "max-bass".into(), ..Default::default() };
        let p = plan_gains(&s);
        assert!(p.bands.iter().all(|g| *g <= 0.001));
        assert!((p.preamp_db + 12.0).abs() < 0.01);
        assert!((p.limiter_db - 6.0).abs() < 0.01);
    }

    #[test]
    fn preset_interpolates() {
        let p = preset("bass").unwrap();
        assert_eq!(p.gain_at(20.0), 6.0);
        let g = p.gain_at(100.0);
        assert!(g < 6.0 && g > 4.0);
    }

    #[test]
    fn limiter_bounds() {
        assert_eq!(limit(0.5), 0.5);
        assert!(limit(5.0) <= 1.0 && limit(-5.0) >= -1.0);
    }

    #[test]
    fn resampler_rate() {
        let mut r = Resampler::new(44100, 48000);
        let input = vec![0.1f32; 44100 * 2];
        let mut out = vec![];
        r.process(&input, &mut out);
        let frames = out.len() / 2;
        assert!((frames as i64 - 48000).abs() < 10, "{frames}");
    }

    #[test]
    fn stretcher_speed() {
        let mut s = Stretcher::new(48000);
        s.set_speed(2.0);
        let input: Vec<f32> = (0..48000 * 4).map(|i| ((i / 2) as f32 * 0.05).sin()).collect();
        let mut out = vec![];
        s.process(&input, &mut out);
        let secs = out.len() as f32 / 2.0 / 48000.0;
        assert!(secs > 0.8 && secs < 1.1, "{secs}");
    }
}
