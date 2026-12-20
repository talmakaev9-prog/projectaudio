//! Podcasts: Apple directory (charts, categories, search, previews), RSS /
//! Atom feeds, OPML, and episode downloads with pause/resume (HTTP Range).

use serde_json::Value;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Mutex};

use crate::config::safe_name;
use crate::db::{Db, Episode, Podcast};
use crate::net;

pub const CATEGORIES: &[&str] = &[
    "News", "Comedy", "True Crime", "Society & Culture", "Technology", "Business", "Science", "History", "Sports",
    "Health & Fitness", "Education", "Music", "Arts", "TV & Film", "Fiction", "Kids & Family", "Religion & Spirituality", "Leisure",
];

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ShowResult {
    pub collection_id: i64,
    pub title: String,
    pub author: String,
    pub feed_url: String,
    pub artwork: String,
    pub genre: String,
    pub genres: Vec<String>,
    pub episode_count: i64,
}

fn s(v: &Value, k: &str) -> String {
    v.get(k).and_then(|x| x.as_str()).unwrap_or("").trim().to_string()
}

fn show(v: &Value) -> Option<ShowResult> {
    let feed = s(v, "feedUrl");
    if feed.is_empty() {
        return None;
    }
    Some(ShowResult {
        collection_id: v.get("collectionId").and_then(|x| x.as_i64()).unwrap_or(0),
        title: s(v, "collectionName"),
        author: s(v, "artistName"),
        feed_url: feed,
        artwork: {
            let a = s(v, "artworkUrl600");
            if a.is_empty() { s(v, "artworkUrl100") } else { a }
        },
        genre: s(v, "primaryGenreName"),
        genres: v.get("genres").and_then(|g| g.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect()).unwrap_or_default(),
        episode_count: v.get("trackCount").and_then(|x| x.as_i64()).unwrap_or(0),
    })
}

/// Apple's directory calls get one retry after a network error.
fn get_json_retry(url: &str) -> Result<Value, String> {
    match net::get_json(url) {
        Ok(v) => Ok(v),
        Err(e) if e.status == 0 => net::get_json(url).map_err(|e| e.to_string()),
        Err(e) => Err(e.to_string()),
    }
}

pub fn search(term: &str, country: &str) -> Result<Vec<ShowResult>, String> {
    let q = net::query(&[("media", "podcast".into()), ("entity", "podcast".into()), ("term", term.into()), ("limit", "50".into()), ("country", country.into())]);
    let v = get_json_retry(&format!("https://itunes.apple.com/search?{q}"))?;
    Ok(v.get("results").and_then(|r| r.as_array()).map(|a| a.iter().filter_map(show).collect()).unwrap_or_default())
}

pub fn lookup(ids: &[i64], country: &str) -> Result<Vec<ShowResult>, String> {
    if ids.is_empty() {
        return Ok(vec![]);
    }
    let idl = ids.iter().map(|i| i.to_string()).collect::<Vec<_>>().join(",");
    let v = get_json_retry(&format!("https://itunes.apple.com/lookup?id={idl}&country={country}"))?;
    let shows: Vec<ShowResult> = v.get("results").and_then(|r| r.as_array()).map(|a| a.iter().filter_map(show).collect()).unwrap_or_default();
    // Keep chart order.
    let by: HashMap<i64, ShowResult> = shows.into_iter().map(|s| (s.collection_id, s)).collect();
    Ok(ids.iter().filter_map(|i| by.get(i).cloned()).collect())
}

/// Top shows for a country (falls back to the US chart).
pub fn charts(country: &str, limit: u32) -> Result<Vec<ShowResult>, String> {
    let get = |cc: &str| -> Result<Vec<i64>, String> {
        let v = get_json_retry(&format!("https://rss.marketingtools.apple.com/api/v2/{cc}/podcasts/top/{limit}/podcasts.json"))?;
        Ok(v.pointer("/feed/results")
            .and_then(|r| r.as_array())
            .map(|a| a.iter().filter_map(|x| x.get("id").and_then(|i| i.as_str()).and_then(|i| i.parse().ok())).collect())
            .unwrap_or_default())
    };
    let (cc, ids) = match get(country) {
        Ok(ids) if !ids.is_empty() => (country.to_string(), ids),
        _ => ("us".to_string(), get("us")?),
    };
    let mut out = vec![];
    for chunk in ids.chunks(50) {
        out.extend(lookup(chunk, &cc)?);
    }
    Ok(out)
}

/// Shows for a category: search by name, Apple's genre matches first.
pub fn category(name: &str, country: &str) -> Result<Vec<ShowResult>, String> {
    let r = search(name, country)?;
    let (a, b): (Vec<_>, Vec<_>) = r.into_iter().partition(|s| s.genre == name || s.genres.iter().any(|g| g == name));
    Ok(a.into_iter().chain(b).collect())
}

#[derive(Clone, Debug)]
pub struct PreviewEpisode {
    pub title: String,
    pub url: String,
    pub publish_ms: Option<i64>,
    pub duration_ms: Option<i64>,
    pub description: String,
}

/// Latest episodes from Apple's index, to preview a show without following it.
pub fn preview(collection_id: i64, country: &str) -> Result<Vec<PreviewEpisode>, String> {
    let v = get_json_retry(&format!("https://itunes.apple.com/lookup?id={collection_id}&entity=podcastEpisode&limit=5&country={country}"))?;
    Ok(v.get("results")
        .and_then(|r| r.as_array())
        .map(|a| {
            a.iter()
                .filter(|e| s(e, "wrapperType") == "podcastEpisode")
                .map(|e| PreviewEpisode {
                    title: s(e, "trackName"),
                    url: s(e, "episodeUrl"),
                    publish_ms: chrono::DateTime::parse_from_rfc3339(&s(e, "releaseDate")).ok().map(|d| d.timestamp_millis()),
                    duration_ms: e.get("trackTimeMillis").and_then(|x| x.as_i64()),
                    description: {
                        let d = s(e, "shortDescription");
                        if d.is_empty() { s(e, "description") } else { d }
                    },
                })
                .filter(|e| !e.url.is_empty())
                .collect()
        })
        .unwrap_or_default())
}

fn text(t: &Option<feed_rs::model::Text>) -> String {
    t.as_ref().map(|t| t.content.trim().to_string()).unwrap_or_default()
}

/// Strips HTML tags and decodes the common entities (show notes).
pub fn plain(html: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut in_tag = false;
    let mut tag = String::new();
    for c in html.chars() {
        match c {
            '<' => {
                in_tag = true;
                tag.clear();
            }
            '>' if in_tag => {
                in_tag = false;
                let t = tag.to_ascii_lowercase();
                if t.starts_with("br") || t.starts_with("/p") || t.starts_with("/li") || t.starts_with("/div") {
                    out.push('\n');
                }
            }
            _ if in_tag => tag.push(c),
            _ => out.push(c),
        }
    }
    let out = out.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&#39;", "'").replace("&nbsp;", " ");
    let mut lines: Vec<&str> = out.lines().map(str::trim).collect();
    lines.dedup_by(|a, b| a.is_empty() && b.is_empty());
    lines.join("\n").trim().to_string()
}

/// Downloads and parses a feed into a show and its episodes.
pub fn fetch_feed(url: &str) -> Result<(Podcast, Vec<Episode>), String> {
    let body = net::get_text(url).map_err(|e| format!("Couldn't load the feed: {e}"))?;
    parse_feed(url, body.as_bytes())
}

pub fn parse_feed(url: &str, body: &[u8]) -> Result<(Podcast, Vec<Episode>), String> {
    let feed = feed_rs::parser::parse(body).map_err(|e| format!("This isn't a podcast feed ({e})"))?;
    let p = Podcast {
        id: 0,
        feed_url: url.to_string(),
        title: text(&feed.title),
        author: feed.authors.first().and_then(|a| a.name.clone()).unwrap_or_default(),
        artwork: feed.logo.as_ref().or(feed.icon.as_ref()).map(|i| i.uri.clone()).unwrap_or_default(),
        description: plain(&text(&feed.description)),
        categories: feed.categories.iter().map(|c| c.label.clone().unwrap_or_else(|| c.term.clone())).collect::<Vec<_>>().join(", "),
    };
    let durations = item_durations(&String::from_utf8_lossy(body));
    let eps = feed
        .entries
        .iter()
        .filter_map(|e| {
            let media = e.media.iter().flat_map(|m| m.content.iter()).find(|c| c.url.is_some());
            let url = media
                .and_then(|c| c.url.as_ref().map(|u| u.to_string()))
                .or_else(|| e.links.iter().find(|l| l.media_type.as_deref().map(|t| t.starts_with("audio")).unwrap_or(false)).map(|l| l.href.clone()))?;
            let dur = e.media.iter().find_map(|m| m.duration).or_else(|| media.and_then(|c| c.duration));
            let duration_ms = dur.map(|d| d.as_millis() as i64).filter(|d| *d > 0).or_else(|| durations.get(&url).copied());
            Some(Episode {
                guid: if e.id.is_empty() { url.clone() } else { e.id.clone() },
                title: text(&e.title),
                description: plain(&e.summary.as_ref().map(|t| t.content.clone()).or_else(|| e.content.as_ref().and_then(|c| c.body.clone())).unwrap_or_default()),
                url,
                publish_ms: e.published.as_ref().or(e.updated.as_ref()).map(|d| d.timestamp().as_millisecond()),
                duration_ms,
                status: "none".into(),
                ..Default::default()
            })
        })
        .collect();
    Ok((p, eps))
}

/// `<itunes:duration>` per enclosure URL (feed-rs drops it in some feeds).
fn item_durations(xml: &str) -> HashMap<String, i64> {
    let item = regex::Regex::new(r"(?s)<item[\s>].*?</item>").unwrap();
    let enc = regex::Regex::new(r#"<enclosure[^>]*\burl\s*=\s*["']([^"']+)["']"#).unwrap();
    let dur = regex::Regex::new(r"<itunes:duration>\s*([0-9:.]+)\s*</itunes:duration>").unwrap();
    let mut m = HashMap::new();
    for it in item.find_iter(xml) {
        let t = it.as_str();
        if let (Some(u), Some(d)) = (enc.captures(t), dur.captures(t)) {
            let secs = d[1].split(':').fold(0.0f64, |acc, p| acc * 60.0 + p.parse::<f64>().unwrap_or(0.0));
            m.insert(u[1].replace("&amp;", "&"), (secs * 1000.0) as i64);
        }
    }
    m
}

// --------------------------------------------------------------------- OPML

pub fn opml_export(shows: &[Podcast]) -> String {
    let esc = |s: &str| s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;");
    let mut o = String::from("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n<head><title>ProjectAudio podcasts</title></head>\n<body>\n");
    for s in shows {
        o.push_str(&format!("  <outline type=\"rss\" text=\"{}\" title=\"{}\" xmlUrl=\"{}\"/>\n", esc(&s.title), esc(&s.title), esc(&s.feed_url)));
    }
    o.push_str("</body>\n</opml>\n");
    o
}

pub fn opml_feeds(xml: &str) -> Vec<String> {
    let re = regex::Regex::new(r#"(?i)xmlUrl\s*=\s*"([^"]+)""#).unwrap();
    re.captures_iter(xml).map(|c| c[1].replace("&amp;", "&")).collect()
}

// ---------------------------------------------------------------- downloads

/// 0 = run, 1 = pause, 2 = cancel
static CONTROL: Mutex<Option<HashMap<i64, Arc<AtomicU8>>>> = Mutex::new(None);

fn control(id: i64) -> Arc<AtomicU8> {
    let mut g = CONTROL.lock().unwrap();
    g.get_or_insert_with(HashMap::new).entry(id).or_insert_with(|| Arc::new(AtomicU8::new(0))).clone()
}

pub fn pause_download(id: i64) {
    control(id).store(1, Ordering::SeqCst);
}

pub fn cancel_download(db: &Db, id: i64) {
    control(id).store(2, Ordering::SeqCst);
    if let Some(e) = db.episode(id) {
        if e.status != "downloading" {
            remove_partial(&e);
            db.clear_download(id);
        }
    }
}

fn part_path(e: &Episode) -> PathBuf {
    crate::config::cache_dir().join(format!("episode-{}.part", e.id))
}

fn remove_partial(e: &Episode) {
    let _ = std::fs::remove_file(part_path(e));
}

pub fn delete_download(db: &Db, e: &Episode) {
    if let Some(p) = &e.local_path {
        let _ = std::fs::remove_file(p);
    }
    remove_partial(e);
    db.clear_download(e.id);
}

/// Starts (or resumes) a download in the background.
pub fn download(db: Db, e: Episode, show_title: String, dir: PathBuf) {
    control(e.id).store(0, Ordering::SeqCst);
    db.set_download(e.id, "downloading", e.downloaded, e.total, None, None);
    std::thread::spawn(move || {
        let ctl = control(e.id);
        match run_download(&db, &e, &show_title, &dir, &ctl) {
            Ok(Some(path)) => {
                let size = std::fs::metadata(&path).map(|m| m.len() as i64).unwrap_or(0);
                db.set_download(e.id, "completed", size, Some(size), Some(&path.to_string_lossy()), None);
            }
            Ok(None) => match ctl.load(Ordering::SeqCst) {
                1 => {
                    let got = std::fs::metadata(part_path(&e)).map(|m| m.len() as i64).unwrap_or(0);
                    db.set_download(e.id, "paused", got, None, None, None)
                }
                _ => {
                    remove_partial(&e);
                    db.clear_download(e.id)
                }
            },
            Err(err) => {
                let got = std::fs::metadata(part_path(&e)).map(|m| m.len() as i64).unwrap_or(0);
                db.set_download(e.id, "failed", got, None, None, Some(&err))
            }
        }
    });
}

fn run_download(db: &Db, e: &Episode, show: &str, dir: &Path, ctl: &AtomicU8) -> Result<Option<PathBuf>, String> {
    let part = part_path(e);
    let have = std::fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
    let mut req = net::stream().get(&e.url);
    if have > 0 {
        req = req.header("Range", &format!("bytes={have}-"));
    }
    let res = req.call().map_err(|err| format!("Couldn't connect: {err}"))?;
    let status = res.status().as_u16();
    if status >= 400 {
        return Err(format!("The server answered {status}"));
    }
    let resumed = status == 206;
    let len: Option<u64> = res.headers().get("content-length").and_then(|v| v.to_str().ok()).and_then(|v| v.parse().ok());
    let ctype = res.headers().get("content-type").and_then(|v| v.to_str().ok()).unwrap_or("").to_string();
    let total = len.map(|l| if resumed { l + have } else { l });
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .append(resumed)
        .truncate(!resumed)
        .open(&part)
        .map_err(|e| e.to_string())?;
    let mut done = if resumed { have } else { 0 };
    let mut reader = res.into_body().into_reader();
    let mut buf = vec![0u8; 64 * 1024];
    let mut last = std::time::Instant::now();
    loop {
        if ctl.load(Ordering::SeqCst) != 0 {
            return Ok(None);
        }
        let n = reader.read(&mut buf).map_err(|e| format!("Download interrupted: {e}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        done += n as u64;
        if last.elapsed().as_millis() > 500 {
            last = std::time::Instant::now();
            db.set_download(e.id, "downloading", done as i64, total.map(|t| t as i64), None, None);
        }
    }
    drop(file);
    let ext = ext_for(&e.url, &ctype);
    let folder = dir.join(safe_name(show));
    std::fs::create_dir_all(&folder).map_err(|e| e.to_string())?;
    let target = unique_path(&folder.join(format!("{}.{ext}", safe_name(&e.title))));
    if std::fs::rename(&part, &target).is_err() {
        std::fs::copy(&part, &target).map_err(|e| e.to_string())?;
        let _ = std::fs::remove_file(&part);
    }
    Ok(Some(target))
}

fn ext_for(url: &str, ctype: &str) -> String {
    let path = url.split('?').next().unwrap_or("");
    if let Some(ext) = path.rsplit('.').next().filter(|e| e.len() <= 4 && crate::config::AUDIO_EXTENSIONS.contains(&e.to_ascii_lowercase().as_str())) {
        return ext.to_ascii_lowercase();
    }
    match ctype {
        t if t.contains("mp4") || t.contains("m4a") || t.contains("aac") => "m4a",
        t if t.contains("ogg") => "ogg",
        t if t.contains("opus") => "opus",
        _ => "mp3",
    }
    .into()
}

/// `name.ext`, or `name (2).ext` if taken. Never overwrites.
pub fn unique_path(p: &Path) -> PathBuf {
    if !p.exists() {
        return p.to_path_buf();
    }
    let stem = p.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let ext = p.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    let dir = p.parent().unwrap_or(Path::new("."));
    (2..).map(|i| dir.join(format!("{stem} ({i}){ext}"))).find(|c| !c.exists()).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_rss() {
        let xml = br#"<?xml version="1.0"?><rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
        <title>Show</title><itunes:author>Me</itunes:author><itunes:image href="https://x/a.jpg"/><description>&lt;p&gt;Hi&lt;/p&gt;</description>
        <item><title>Ep 1</title><guid>g1</guid><pubDate>Mon, 07 Dec 2026 10:00:00 GMT</pubDate><itunes:duration>01:02:03</itunes:duration>
        <enclosure url="https://x/1.mp3" type="audio/mpeg" length="5"/></item></channel></rss>"#;
        let (p, e) = parse_feed("https://f", xml).unwrap();
        assert_eq!(p.title, "Show");
        assert_eq!(p.artwork, "https://x/a.jpg");
        assert_eq!(e.len(), 1);
        assert_eq!(e[0].url, "https://x/1.mp3");
        assert_eq!(e[0].duration_ms, Some(3723000));
        assert!(e[0].publish_ms.is_some());
    }

    #[test]
    fn opml_roundtrip() {
        let x = opml_export(&[Podcast { title: "A & B".into(), feed_url: "https://f?a=1&b=2".into(), ..Default::default() }]);
        assert_eq!(opml_feeds(&x), vec!["https://f?a=1&b=2".to_string()]);
    }

    #[test]
    fn html_to_text() {
        assert_eq!(plain("<p>Hello &amp; bye</p><p>Two</p>"), "Hello & bye\nTwo");
    }
}
