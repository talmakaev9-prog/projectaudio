//! Opening something to play: local files, HTTP files (seekable with Range),
//! Icecast/Shoutcast streams (ICY titles), HLS (live and VOD, AAC/MP3 in raw
//! or MPEG-TS segments) and .pls / .m3u station playlists.

use std::collections::VecDeque;
use std::io::{self, Read, Seek, SeekFrom};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use symphonia::core::codecs::audio::{AudioDecoder, AudioDecoderOptions};
use symphonia::core::codecs::registry::CodecRegistry;
use symphonia::core::formats::probe::Hint;
use symphonia::core::formats::{FormatOptions, FormatReader, TrackType};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;

use crate::net;

pub type Shared<T> = Arc<Mutex<T>>;

fn codecs() -> &'static CodecRegistry {
    static R: OnceLock<CodecRegistry> = OnceLock::new();
    R.get_or_init(|| {
        let mut r = CodecRegistry::new();
        symphonia::default::register_enabled_codecs(&mut r);
        r.register_audio_decoder_at_tier::<symphonia_opus::OpusDecoder>(symphonia::core::common::Tier::Fallback);
        r
    })
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum SeekKind {
    /// The format reader seeks.
    Native,
    /// Reopen the source at the wanted time (HLS VOD).
    Reopen,
    /// Live: no seeking.
    None,
}

pub struct Opened {
    pub format: Box<dyn FormatReader>,
    pub decoder: Box<dyn AudioDecoder>,
    pub track_id: u32,
    pub sample_rate: u32,
    pub duration: Option<f64>,
    pub live: bool,
    /// Time of the first decoded sample (HLS VOD opened mid-way).
    pub base: f64,
    pub seek: SeekKind,
    pub icy_title: Option<Shared<Option<String>>>,
    pub info: String,
}

pub fn is_remote(uri: &str) -> bool {
    uri.starts_with("http://") || uri.starts_with("https://")
}

/// Opens `uri` for playback starting at `start` seconds.
pub fn open(uri: &str, start: f64, stop: Arc<AtomicBool>) -> Result<Opened, String> {
    let uri = uri.strip_prefix("file://").unwrap_or(uri);
    if !is_remote(uri) {
        let f = std::fs::File::open(uri).map_err(|e| format!("Can't open file: {e}"))?;
        let mut hint = Hint::new();
        if let Some(ext) = std::path::Path::new(uri).extension().and_then(|e| e.to_str()) {
            hint.with_extension(ext);
        }
        return finish(Box::new(f), hint, false, 0.0, SeekKind::Native, None, start);
    }
    open_remote(uri, start, stop, 0)
}

fn open_remote(url: &str, start: f64, stop: Arc<AtomicBool>, depth: u8) -> Result<Opened, String> {
    if depth > 3 {
        return Err("Too many playlist redirects".into());
    }
    let lower = url.to_ascii_lowercase();
    let path = lower.split('?').next().unwrap_or("");
    if path.ends_with(".m3u8") {
        return open_hls(url, start, stop);
    }
    let res = net::stream()
        .get(url)
        .header("Icy-MetaData", "1")
        .call()
        .map_err(|e| format!("Can't connect: {e}"))?;
    let status = res.status().as_u16();
    if status >= 400 {
        return Err(http_error(status, res));
    }
    let ctype = header(&res, "content-type").unwrap_or_default().to_ascii_lowercase();
    if ctype.contains("mpegurl") || path.ends_with(".m3u") || path.ends_with(".pls") || ctype.contains("scpls") {
        let mut body = res.into_body();
        let text = body.with_config().limit(1024 * 1024).read_to_string().map_err(|e| e.to_string())?;
        if text.contains("#EXT-X-") {
            return open_hls(url, start, stop);
        }
        let next = first_stream_in_playlist(&text).ok_or("The station's playlist has no stream in it")?;
        let next = join_url(url, &next);
        return open_remote(&next, start, stop, depth + 1);
    }
    let len: Option<u64> = header(&res, "content-length").and_then(|v| v.parse().ok());
    let ranges = header(&res, "accept-ranges").map(|v| v.contains("bytes")).unwrap_or(false);
    let metaint: Option<usize> = header(&res, "icy-metaint").and_then(|v| v.parse().ok());
    let is_icy = metaint.is_some() || header(&res, "icy-name").is_some() || header(&res, "icy-br").is_some();
    let live = is_icy || len.is_none();
    let mut info = vec![];
    if let Some(br) = header(&res, "icy-br") {
        info.push(format!("{br} kbps"));
    }
    let title = Arc::new(Mutex::new(None));
    let src = HttpSource {
        url: url.to_string(),
        reader: Mutex::new(Box::new(res.into_body().into_reader())),
        pos: 0,
        len,
        seekable: !live && ranges && len.is_some(),
        metaint,
        until_meta: metaint.unwrap_or(0),
        title: title.clone(),
        stop,
    };
    let mut hint = Hint::new();
    if ctype.contains("mpeg") || path.ends_with(".mp3") {
        hint.with_extension("mp3");
    } else if ctype.contains("aac") {
        hint.with_extension("aac");
    } else if ctype.contains("ogg") {
        hint.with_extension("ogg");
    } else if ctype.contains("flac") {
        hint.with_extension("flac");
    } else if let Some(ext) = path.rsplit('.').next().filter(|e| e.len() <= 4) {
        hint.with_extension(ext);
    }
    let seek = if src.seekable { SeekKind::Native } else { SeekKind::None };
    let mut o = finish(Box::new(src), hint, live, 0.0, seek, if is_icy { Some(title) } else { None }, start)?;
    if !info.is_empty() {
        o.info = format!("{} · {}", o.info, info.join(" · "));
    }
    Ok(o)
}

fn http_error(status: u16, mut res: ureq::http::Response<ureq::Body>) -> String {
    let body = res.body_mut().with_config().limit(4096).read_to_string().unwrap_or_default();
    let code = serde_json::from_str::<serde_json::Value>(&body)
        .ok()
        .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(str::to_string))
        .unwrap_or_default();
    crate::radio::radiko_error_text(status, &code).unwrap_or_else(|| format!("The server answered {status}"))
}

fn header(res: &ureq::http::Response<ureq::Body>, name: &str) -> Option<String> {
    res.headers().get(name).and_then(|v| v.to_str().ok()).map(|s| s.trim().to_string())
}

fn finish(
    src: Box<dyn MediaSource>,
    hint: Hint,
    live: bool,
    base: f64,
    seek: SeekKind,
    icy_title: Option<Shared<Option<String>>>,
    start: f64,
) -> Result<Opened, String> {
    let mss = MediaSourceStream::new(src, Default::default());
    let format = symphonia::default::get_probe()
        .probe(&hint, mss, FormatOptions::default(), MetadataOptions::default())
        .map_err(|e| format!("Unsupported audio format ({e})"))?;
    let track = format.default_track(TrackType::Audio).ok_or("No audio in this file")?;
    let track_id = track.id;
    let params = track.codec_params.as_ref().and_then(|p| p.audio()).ok_or("No audio in this file")?.clone();
    let sample_rate = params.sample_rate.unwrap_or(44100);
    let duration = match (track.num_frames, track.duration, track.time_base) {
        (Some(n), _, _) if n > 0 => Some(n as f64 / sample_rate as f64),
        (_, Some(d), Some(tb)) => tb.calc_duration(d).map(|t| t.as_secs_f64()),
        _ => None,
    };
    let decoder = codecs()
        .make_audio_decoder(&params, &AudioDecoderOptions::default())
        .map_err(|e| format!("Can't decode this audio ({e})"))?;
    let codec = decoder.codec_info().short_name.to_uppercase();
    let ch = params.channels.as_ref().map(|c| c.count()).unwrap_or(2);
    let info = format!("{codec} · {:.1} kHz · {}", sample_rate as f64 / 1000.0, if ch == 1 { "mono" } else { "stereo" });
    let mut o = Opened { format, decoder, track_id, sample_rate, duration, live, base, seek, icy_title, info };
    if start > 0.5 && seek == SeekKind::Native {
        seek_native(&mut o, start)?;
    }
    Ok(o)
}

/// Seeks the format reader; returns the time actually reached.
pub fn seek_native(o: &mut Opened, secs: f64) -> Result<f64, String> {
    use symphonia::core::formats::{SeekMode, SeekTo};
    use symphonia::core::units::Time;
    let time = Time::try_from_secs_f64(secs.max(0.0)).ok_or("bad time")?;
    o.format
        .seek(SeekMode::Accurate, SeekTo::Time { time, track_id: Some(o.track_id) })
        .map_err(|e| format!("Can't seek: {e}"))?;
    o.decoder.reset();
    Ok(secs)
}

// --------------------------------------------------------------------- HTTP

struct HttpSource {
    url: String,
    reader: Mutex<Box<dyn Read + Send>>,
    pos: u64,
    len: Option<u64>,
    seekable: bool,
    metaint: Option<usize>,
    until_meta: usize,
    title: Shared<Option<String>>,
    stop: Arc<AtomicBool>,
}

impl HttpSource {
    fn read_exact_raw(&mut self, buf: &mut [u8]) -> io::Result<()> {
        self.reader.get_mut().unwrap().read_exact(buf)
    }
}

impl Read for HttpSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.stop.load(Ordering::Relaxed) {
            return Ok(0);
        }
        if let Some(mi) = self.metaint {
            if self.until_meta == 0 {
                let mut l = [0u8; 1];
                self.read_exact_raw(&mut l)?;
                let n = l[0] as usize * 16;
                if n > 0 {
                    let mut m = vec![0u8; n];
                    self.read_exact_raw(&mut m)?;
                    if let Some(t) = parse_icy_title(&m) {
                        *self.title.lock().unwrap() = Some(t);
                    }
                }
                self.until_meta = mi;
            }
            let want = buf.len().min(self.until_meta);
            let n = self.reader.get_mut().unwrap().read(&mut buf[..want])?;
            self.until_meta -= n;
            self.pos += n as u64;
            return Ok(n);
        }
        let n = self.reader.get_mut().unwrap().read(buf)?;
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for HttpSource {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let target = match to {
            SeekFrom::Start(p) => p as i64,
            SeekFrom::Current(d) => self.pos as i64 + d,
            SeekFrom::End(d) => self.len.ok_or_else(|| io::Error::other("no length"))? as i64 + d,
        };
        if target < 0 {
            return Err(io::Error::other("seek before start"));
        }
        let target = target as u64;
        if target == self.pos {
            return Ok(target);
        }
        if !self.seekable {
            return Err(io::Error::other("stream is not seekable"));
        }
        let res = net::stream()
            .get(&self.url)
            .header("Range", &format!("bytes={target}-"))
            .call()
            .map_err(io::Error::other)?;
        if res.status().as_u16() != 206 {
            return Err(io::Error::other("server ignored the range request"));
        }
        *self.reader.get_mut().unwrap() = Box::new(res.into_body().into_reader());
        self.pos = target;
        Ok(target)
    }
}

impl MediaSource for HttpSource {
    fn is_seekable(&self) -> bool {
        self.seekable
    }
    fn byte_len(&self) -> Option<u64> {
        self.len
    }
}

pub fn parse_icy_title(m: &[u8]) -> Option<String> {
    let s = String::from_utf8_lossy(m);
    let start = s.find("StreamTitle='")? + 13;
    let rest = &s[start..];
    let end = rest.find("';").unwrap_or(rest.trim_end_matches('\0').len());
    let t = rest[..end].trim().to_string();
    if t.is_empty() { None } else { Some(t) }
}

/// First stream URL in a .pls or plain .m3u.
pub fn first_stream_in_playlist(text: &str) -> Option<String> {
    for line in text.lines() {
        let l = line.trim();
        if let Some(rest) = l.split_once('=').filter(|(k, _)| k.to_ascii_lowercase().starts_with("file")).map(|(_, v)| v) {
            return Some(rest.trim().to_string());
        }
        if !l.is_empty() && !l.starts_with('#') && !l.starts_with('[') && !l.contains('=') {
            return Some(l.to_string());
        }
    }
    None
}

pub fn join_url(base: &str, rel: &str) -> String {
    if is_remote(rel) {
        return rel.to_string();
    }
    let (scheme, rest) = base.split_once("://").unwrap_or(("https", base));
    let host = rest.split('/').next().unwrap_or("");
    if rel.starts_with("//") {
        return format!("{scheme}:{rel}");
    }
    if rel.starts_with('/') {
        return format!("{scheme}://{host}{rel}");
    }
    let path = rest.split('?').next().unwrap_or(rest);
    let dir = match path.rfind('/') {
        Some(i) => &path[..=i],
        None => "/",
    };
    let dir = if dir.starts_with(host) { dir.to_string() } else { format!("{host}/") };
    format!("{scheme}://{dir}{rel}")
}

// ---------------------------------------------------------------------- HLS

#[derive(Clone, Debug)]
pub struct Segment {
    pub seq: u64,
    pub url: String,
    pub dur: f64,
}

#[derive(Debug, Default)]
pub struct Playlist {
    pub segments: Vec<Segment>,
    pub target: f64,
    pub ended: bool,
    pub variants: Vec<(u64, String)>,
    pub fmp4: bool,
    pub encrypted: bool,
}

pub fn parse_m3u8(base: &str, text: &str) -> Playlist {
    let mut p = Playlist { target: 6.0, ..Default::default() };
    let mut seq = 0u64;
    let mut dur = 0.0;
    let mut variant_bw: Option<u64> = None;
    for line in text.lines() {
        let l = line.trim();
        if l.is_empty() {
            continue;
        }
        if let Some(v) = l.strip_prefix("#EXT-X-TARGETDURATION:") {
            p.target = v.trim().parse().unwrap_or(6.0);
        } else if let Some(v) = l.strip_prefix("#EXT-X-MEDIA-SEQUENCE:") {
            seq = v.trim().parse().unwrap_or(0);
        } else if let Some(v) = l.strip_prefix("#EXTINF:") {
            dur = v.split(',').next().and_then(|d| d.trim().parse().ok()).unwrap_or(0.0);
        } else if l.starts_with("#EXT-X-ENDLIST") {
            p.ended = true;
        } else if l.starts_with("#EXT-X-MAP") {
            p.fmp4 = true;
        } else if let Some(v) = l.strip_prefix("#EXT-X-KEY:") {
            if !v.contains("METHOD=NONE") {
                p.encrypted = true;
            }
        } else if let Some(v) = l.strip_prefix("#EXT-X-STREAM-INF:") {
            variant_bw = Some(
                v.split(',')
                    .find_map(|kv| kv.trim().strip_prefix("BANDWIDTH=").and_then(|b| b.parse().ok()))
                    .unwrap_or(0),
            );
        } else if !l.starts_with('#') {
            let url = join_url(base, l);
            if let Some(bw) = variant_bw.take() {
                p.variants.push((bw, url));
            } else {
                p.segments.push(Segment { seq, url, dur });
                seq += 1;
                dur = 0.0;
            }
        }
    }
    p
}

/// Fetches HLS segments on its own thread so a slow download (for example
/// while yt-dlp is busy) doesn't starve playback: several segments are kept ready.
struct HlsSource {
    cur: io::Cursor<Vec<u8>>,
    rx: crossbeam_channel::Receiver<Result<Vec<u8>, String>>,
    stop: Arc<AtomicBool>,
}

/// Segments ready ahead of playback (about 20–40 s of audio for typical streams).
const HLS_PREFETCH: usize = 4;

struct HlsFeed {
    url: String,
    live: bool,
    queue: VecDeque<Segment>,
    next_seq: u64,
    target: f64,
    stop: Arc<AtomicBool>,
    last_poll: Instant,
    misses: u32,
}

fn fetch_playlist(url: &str) -> Result<Playlist, String> {
    let res = net::stream().get(url).call().map_err(|e| format!("Can't connect: {e}"))?;
    let status = res.status().as_u16();
    if status >= 400 {
        return Err(http_error(status, res));
    }
    let text = res.into_body().with_config().limit(4 * 1024 * 1024).read_to_string().map_err(|e| e.to_string())?;
    Ok(parse_m3u8(url, &text))
}

/// Resolves a master playlist to its best variant.
pub fn resolve_media_playlist(url: &str) -> Result<(String, Playlist), String> {
    let mut url = url.to_string();
    for _ in 0..3 {
        let p = fetch_playlist(&url)?;
        if p.variants.is_empty() {
            if p.fmp4 {
                return Err("This stream uses fMP4 segments, which aren't supported".into());
            }
            if p.encrypted {
                return Err("This stream is encrypted".into());
            }
            return Ok((url, p));
        }
        // Highest bandwidth audio variant.
        url = p.variants.iter().max_by_key(|v| v.0).unwrap().1.clone();
    }
    Err("Playlist nesting too deep".into())
}

pub fn fetch_segment(url: &str) -> Result<Vec<u8>, String> {
    let res = net::stream().get(url).call().map_err(|e| e.to_string())?;
    let status = res.status().as_u16();
    if status >= 400 {
        return Err(http_error(status, res));
    }
    let data = res.into_body().with_config().limit(64 * 1024 * 1024).read_to_vec().map_err(|e| e.to_string())?;
    Ok(elementary(data))
}

/// Raw AAC/MP3 from a segment: TS demuxed, leading ID3 stripped.
pub fn elementary(data: Vec<u8>) -> Vec<u8> {
    let data = if data.len() >= 188 && data[0] == 0x47 && (data.len() < 376 || data[188] == 0x47) { ts_demux(&data) } else { data };
    strip_id3(data)
}

fn strip_id3(mut d: Vec<u8>) -> Vec<u8> {
    while d.len() > 10 && &d[0..3] == b"ID3" {
        let size = ((d[6] as usize & 0x7f) << 21) | ((d[7] as usize & 0x7f) << 14) | ((d[8] as usize & 0x7f) << 7) | (d[9] as usize & 0x7f);
        let footer = if d[5] & 0x10 != 0 { 10 } else { 0 };
        let total = (10 + size + footer).min(d.len());
        d.drain(..total);
    }
    d
}

/// Minimal MPEG-TS demuxer: the first AAC/MP3 audio stream's payload.
pub fn ts_demux(d: &[u8]) -> Vec<u8> {
    let mut pmt_pid: Option<u16> = None;
    let mut audio_pid: Option<u16> = None;
    let mut out = Vec::with_capacity(d.len());
    for pkt in d.chunks_exact(188) {
        if pkt[0] != 0x47 {
            continue;
        }
        let pusi = pkt[1] & 0x40 != 0;
        let pid = ((pkt[1] as u16 & 0x1f) << 8) | pkt[2] as u16;
        let afc = (pkt[3] >> 4) & 0x3;
        let mut off = 4;
        if afc & 0x2 != 0 {
            off += 1 + pkt[4] as usize;
        }
        if afc & 0x1 == 0 || off >= 188 {
            continue;
        }
        let payload = &pkt[off..];
        if pid == 0 && pusi {
            // PAT
            let p = &payload[1 + payload[0] as usize..];
            if p.len() >= 12 {
                pmt_pid = Some(((p[10] as u16 & 0x1f) << 8) | p[11] as u16);
            }
        } else if Some(pid) == pmt_pid && pusi && audio_pid.is_none() {
            let p = &payload[1 + payload[0] as usize..];
            if p.len() < 12 {
                continue;
            }
            let section_len = (((p[1] as usize) & 0x0f) << 8) | p[2] as usize;
            let info_len = (((p[10] as usize) & 0x0f) << 8) | p[11] as usize;
            let mut i = 12 + info_len;
            let end = (3 + section_len).saturating_sub(4).min(p.len());
            while i + 5 <= end {
                let st = p[i];
                let epid = ((p[i + 1] as u16 & 0x1f) << 8) | p[i + 2] as u16;
                let es_len = (((p[i + 3] as usize) & 0x0f) << 8) | p[i + 4] as usize;
                if matches!(st, 0x0f | 0x03 | 0x04) {
                    audio_pid = Some(epid);
                    break;
                }
                i += 5 + es_len;
            }
        } else if Some(pid) == audio_pid {
            if pusi && payload.len() >= 9 && payload[0..3] == [0, 0, 1] {
                let hdr = 9 + payload[8] as usize;
                if hdr < payload.len() {
                    out.extend_from_slice(&payload[hdr..]);
                }
            } else if !pusi {
                out.extend_from_slice(payload);
            }
        }
    }
    out
}

impl HlsFeed {
    fn poll(&mut self) -> Result<(), String> {
        let p = fetch_playlist(&self.url)?;
        self.target = p.target;
        for s in p.segments {
            if s.seq >= self.next_seq {
                self.next_seq = s.seq + 1;
                self.queue.push_back(s);
            }
        }
        if p.ended {
            self.live = false;
        }
        self.last_poll = Instant::now();
        Ok(())
    }
}

impl HlsFeed {
    /// The next segment's bytes; None at the end of a finished stream.
    fn next(&mut self) -> Result<Option<Vec<u8>>, String> {
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return Ok(None);
            }
            if let Some(seg) = self.queue.pop_front() {
                match fetch_segment(&seg.url) {
                    Ok(d) => {
                        self.misses = 0;
                        return Ok(Some(d));
                    }
                    Err(e) => {
                        self.misses += 1;
                        if self.misses > 3 {
                            return Err(e);
                        }
                    }
                }
                continue;
            }
            if !self.live {
                return Ok(None);
            }
            let wait = Duration::from_secs_f64((self.target / 2.0).clamp(1.0, 5.0));
            let since = self.last_poll.elapsed();
            if since < wait {
                std::thread::sleep((wait - since).min(Duration::from_millis(300)));
                continue;
            }
            if let Err(e) = self.poll() {
                self.misses += 1;
                if self.misses > 5 {
                    return Err(e);
                }
            }
        }
    }

    fn spawn(mut self) -> crossbeam_channel::Receiver<Result<Vec<u8>, String>> {
        let (tx, rx) = crossbeam_channel::bounded(HLS_PREFETCH);
        std::thread::spawn(move || {
            loop {
                let item = match self.next() {
                    Ok(Some(d)) => Ok(d),
                    Ok(None) => break,
                    Err(e) => Err(e),
                };
                let failed = item.is_err();
                // Fails once playback dropped the receiver.
                if tx.send(item).is_err() || failed {
                    break;
                }
            }
        });
        rx
    }
}

impl Read for HlsSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            if self.stop.load(Ordering::Relaxed) {
                return Ok(0);
            }
            let n = self.cur.read(buf)?;
            if n > 0 {
                return Ok(n);
            }
            match self.rx.recv_timeout(Duration::from_millis(300)) {
                Ok(Ok(d)) => self.cur = io::Cursor::new(d),
                Ok(Err(e)) => return Err(io::Error::other(e)),
                Err(crossbeam_channel::RecvTimeoutError::Timeout) => continue,
                Err(crossbeam_channel::RecvTimeoutError::Disconnected) => return Ok(0),
            }
        }
    }
}

impl Seek for HlsSource {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        match to {
            SeekFrom::Current(0) => Ok(self.cur.position()),
            _ => Err(io::Error::other("not seekable")),
        }
    }
}

impl MediaSource for HlsSource {
    fn is_seekable(&self) -> bool {
        false
    }
    fn byte_len(&self) -> Option<u64> {
        None
    }
}

fn open_hls(url: &str, start: f64, stop: Arc<AtomicBool>) -> Result<Opened, String> {
    let (media_url, p) = resolve_media_playlist(url)?;
    let live = !p.ended;
    let total: f64 = p.segments.iter().map(|s| s.dur).sum();
    let mut queue: VecDeque<Segment> = VecDeque::new();
    let mut base = 0.0;
    let mut acc = 0.0;
    let next_seq = p.segments.last().map(|s| s.seq + 1).unwrap_or(0);
    if live {
        // Start three segments from the live edge, like most players.
        let n = p.segments.len();
        queue.extend(p.segments.into_iter().skip(n.saturating_sub(3)));
    } else {
        for s in p.segments {
            if acc + s.dur <= start {
                acc += s.dur;
                continue;
            }
            if queue.is_empty() {
                base = acc;
            }
            queue.push_back(s);
        }
    }
    let feed = HlsFeed { url: media_url, live, queue, next_seq, target: p.target, stop: stop.clone(), last_poll: Instant::now(), misses: 0 };
    let src = HlsSource { cur: io::Cursor::new(vec![]), rx: feed.spawn(), stop };
    let mut hint = Hint::new();
    hint.with_extension("aac");
    let mut o = finish(Box::new(src), hint, live, base, if live { SeekKind::None } else { SeekKind::Reopen }, None, 0.0)?;
    o.duration = if live { None } else { Some(total) };
    o.info = format!("{} · HLS", o.info);
    Ok(o)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn icy_title() {
        assert_eq!(parse_icy_title(b"StreamTitle='Artist - Song';StreamUrl='';\0\0").as_deref(), Some("Artist - Song"));
        assert_eq!(parse_icy_title(b"StreamTitle='';"), None);
    }

    #[test]
    fn playlists() {
        assert_eq!(first_stream_in_playlist("[playlist]\nFile1=https://a/b\nTitle1=x").as_deref(), Some("https://a/b"));
        assert_eq!(first_stream_in_playlist("#EXTM3U\n#EXTINF:-1,x\nhttps://s/1\n").as_deref(), Some("https://s/1"));
    }

    #[test]
    fn urls() {
        assert_eq!(join_url("https://h.com/a/b/list.m3u8?k=1", "seg1.aac"), "https://h.com/a/b/seg1.aac");
        assert_eq!(join_url("https://h.com/a/list.m3u8", "/v1/hls?u=x"), "https://h.com/v1/hls?u=x");
        assert_eq!(join_url("https://h.com/a/list.m3u8", "https://o.com/x"), "https://o.com/x");
    }

    #[test]
    fn m3u8() {
        let p = parse_m3u8(
            "https://h/x/p.m3u8",
            "#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXT-X-MEDIA-SEQUENCE:7\n#EXTINF:5.0,\na.aac\n#EXTINF:4.5,\nb.aac\n#EXT-X-ENDLIST\n",
        );
        assert_eq!(p.segments.len(), 2);
        assert_eq!(p.segments[1].seq, 8);
        assert!(p.ended);
        let m = parse_m3u8("https://h/m.m3u8", "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=64000\nlo.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=128000\nhi.m3u8\n");
        assert_eq!(m.variants.len(), 2);
    }

    #[test]
    fn id3_strip() {
        let mut d = b"ID3\x04\x00\x00\x00\x00\x00\x02ab".to_vec();
        d.extend_from_slice(&[0xff, 0xf1]);
        assert_eq!(strip_id3(d), vec![0xff, 0xf1]);
    }
}

#[cfg(test)]
mod hls_live_test {
    /// Needs a local HLS stream: HLS_TEST_URL=http://127.0.0.1:8766/out.m3u8 cargo test -- --ignored hls_decodes
    #[test]
    #[ignore]
    fn hls_decodes() {
        let url = std::env::var("HLS_TEST_URL").unwrap();
        let mut o = super::open(&url, 0.0, Default::default()).unwrap();
        let mut packets = 0;
        while let Ok(Some(p)) = o.format.next_packet() {
            o.decoder.decode(&p).unwrap();
            packets += 1;
        }
        assert!(packets > 500, "only {packets} packets");
    }
}
