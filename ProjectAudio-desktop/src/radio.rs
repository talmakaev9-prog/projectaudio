//! Radio Browser (public directory, mirrors) and Radiko through your proxy.

use serde_json::Value;
use std::sync::Mutex;

use crate::db::Station;
use crate::net::{self, HttpError};

// ------------------------------------------------------------ Radio Browser

static MIRROR: Mutex<Option<String>> = Mutex::new(None);

const FALLBACK_MIRRORS: &[&str] = &[
    "https://de1.api.radio-browser.info",
    "https://nl1.api.radio-browser.info",
    "https://at1.api.radio-browser.info",
    "https://fi1.api.radio-browser.info",
    "https://de2.api.radio-browser.info",
];

pub fn set_cached_mirror(m: &str) {
    if !m.is_empty() {
        *MIRROR.lock().unwrap() = Some(m.to_string());
    }
}

pub fn cached_mirror() -> String {
    MIRROR.lock().unwrap().clone().unwrap_or_default()
}

/// Candidate mirrors: the cached one first, then the server list, raced.
fn resolve_mirror() -> Result<String, String> {
    if let Some(m) = MIRROR.lock().unwrap().clone() {
        return Ok(m);
    }
    let mut cands: Vec<String> = net::get_json("https://all.api.radio-browser.info/json/servers")
        .ok()
        .and_then(|v| v.as_array().cloned())
        .map(|a| a.iter().filter_map(|s| s.get("name").and_then(|n| n.as_str()).map(|n| format!("https://{n}"))).collect())
        .unwrap_or_default();
    cands.sort();
    cands.dedup();
    if cands.is_empty() {
        cands = FALLBACK_MIRRORS.iter().map(|s| s.to_string()).collect();
    }
    let (tx, rx) = crossbeam_channel::unbounded();
    for c in cands.iter().cloned() {
        let tx = tx.clone();
        std::thread::spawn(move || {
            if net::get_text(&format!("{c}/json/stats")).is_ok() {
                let _ = tx.send(c);
            }
        });
    }
    drop(tx);
    let m = rx.recv_timeout(std::time::Duration::from_secs(10)).map_err(|_| "Radio Browser is unreachable. Check your connection.".to_string())?;
    *MIRROR.lock().unwrap() = Some(m.clone());
    Ok(m)
}

fn rb_get(path_query: &str) -> Result<Value, String> {
    let mut last = String::new();
    for _ in 0..3 {
        let m = resolve_mirror()?;
        match net::get_json(&format!("{m}{path_query}")) {
            Ok(v) => return Ok(v),
            Err(e) => {
                last = e.to_string();
                // Move on to another mirror.
                *MIRROR.lock().unwrap() = None;
            }
        }
    }
    Err(format!("Radio Browser failed: {last}"))
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct SearchQuery {
    pub name: String,
    pub tag: String,
    pub country_code: String,
    pub language: String,
    pub codec: String,
    pub bitrate_min: u32,
    /// clickcount | votes | clicktrend | name | bitrate | changetimestamp | random
    pub order: String,
    pub reverse: bool,
    pub https_only: bool,
    pub limit: u32,
    pub offset: u32,
}

impl SearchQuery {
    pub fn popular() -> Self {
        SearchQuery { order: "clickcount".into(), reverse: true, limit: 60, ..Default::default() }
    }

    fn to_query(&self) -> String {
        let mut q: Vec<(&str, String)> = vec![];
        if !self.name.is_empty() {
            q.push(("name", self.name.clone()));
        }
        if !self.tag.is_empty() {
            q.push(("tag", self.tag.clone()));
        }
        if !self.country_code.is_empty() {
            q.push(("countrycode", self.country_code.clone()));
        }
        if !self.language.is_empty() {
            q.push(("language", self.language.clone()));
            q.push(("languageExact", "true".into()));
        }
        if !self.codec.is_empty() {
            q.push(("codec", self.codec.clone()));
        }
        if self.bitrate_min > 0 {
            q.push(("bitrateMin", self.bitrate_min.to_string()));
        }
        q.push(("limit", self.limit.max(1).to_string()));
        q.push(("offset", self.offset.to_string()));
        q.push(("order", if self.order.is_empty() { "clickcount".into() } else { self.order.clone() }));
        q.push(("reverse", self.reverse.to_string()));
        q.push(("hidebroken", "true".into()));
        if self.https_only {
            q.push(("is_https", "true".into()));
        }
        net::query(&q)
    }
}

fn s(v: &Value, k: &str) -> String {
    match v.get(k) {
        Some(Value::String(s)) => s.trim().to_string(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn i(v: &Value, k: &str) -> i64 {
    v.get(k).and_then(|x| x.as_i64().or_else(|| x.as_str().and_then(|s| s.parse().ok()))).unwrap_or(0)
}

pub fn rb_station(v: &Value) -> Station {
    let resolved = s(v, "url_resolved");
    Station {
        id: 0,
        source: "radio_browser".into(),
        uuid: s(v, "stationuuid"),
        name: s(v, "name"),
        stream_url: if resolved.is_empty() { s(v, "url") } else { resolved },
        homepage: s(v, "homepage"),
        favicon: s(v, "favicon"),
        codec: s(v, "codec"),
        bitrate: i(v, "bitrate"),
        country: s(v, "country"),
        language: s(v, "language"),
        tags: s(v, "tags"),
        favorite: false,
    }
}

pub fn search(q: &SearchQuery) -> Result<Vec<Station>, String> {
    let v = rb_get(&format!("/json/stations/search?{}", q.to_query()))?;
    Ok(v.as_array().map(|a| a.iter().map(rb_station).filter(|s| !s.stream_url.is_empty()).collect()).unwrap_or_default())
}

/// Fresh stream URL for a saved station.
pub fn refresh(uuid: &str) -> Option<Station> {
    rb_get(&format!("/json/stations/byuuid?uuids={}", net::enc(uuid))).ok()?.as_array()?.first().map(rb_station)
}

#[derive(Clone, Debug)]
pub struct Facet {
    pub name: String,
    pub code: String,
    pub count: i64,
}

/// countries | languages | tags | codecs
pub fn facets(kind: &str) -> Result<Vec<Facet>, String> {
    let extra = if kind == "tags" { "&limit=400" } else { "" };
    let v = rb_get(&format!("/json/{kind}?order=stationcount&reverse=true&hidebroken=true{extra}"))?;
    Ok(v.as_array()
        .map(|a| {
            a.iter()
                .map(|f| Facet { name: s(f, "name"), code: s(f, "iso_3166_1"), count: i(f, "stationcount") })
                .filter(|f| !f.name.is_empty() && f.count > 0)
                .collect()
        })
        .unwrap_or_default())
}

// ------------------------------------------------------------------- Radiko

#[derive(Clone, Debug, Default, PartialEq)]
pub struct RadikoStation {
    pub id: String,
    pub name: String,
    pub ascii_name: String,
    pub logo: String,
    pub area_id: String,
    pub timefree: bool,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Program {
    pub title: String,
    pub performer: String,
    pub description: String,
    pub image: String,
    pub starts_at: i64,
    pub ends_at: i64,
    pub ft: String,
    pub to: String,
}

#[derive(Clone)]
pub struct Radiko {
    pub base: String,
    pub key: String,
}

/// Error text the UI shows for proxy errors.
pub fn radiko_error_text(status: u16, code: &str) -> Option<String> {
    Some(match (status, code) {
        (401, _) | (_, "invalid_proxy_key") => "Radiko key rejected. Check Settings → Radiko.".into(),
        (451, _) | (_, "out-of-area") => "The Radiko server lost its Japan connection (VPN down).".into(),
        (403, "outside-area") => "This station isn't in your Radiko area.".into(),
        (502, _) | (_, "upstream") => "Radiko didn't answer. Try again.".into(),
        (400, "invalid_params") => "Bad time range for this show.".into(),
        _ => return None,
    })
}

fn map_err(e: HttpError) -> String {
    if e.status == 0 {
        return format!("Radiko server unreachable: {}", e.body);
    }
    let code = serde_json::from_str::<Value>(&e.body).ok().map(|v| s(&v, "error")).unwrap_or_default();
    radiko_error_text(e.status, &code).unwrap_or_else(|| format!("Radiko server error {}", e.status))
}

fn program(v: &Value) -> Program {
    Program {
        title: s(v, "title"),
        performer: s(v, "performer"),
        description: s(v, "description"),
        image: s(v, "image"),
        starts_at: i(v, "startsAt"),
        ends_at: i(v, "endsAt"),
        ft: s(v, "ft"),
        to: s(v, "to"),
    }
}

impl Radiko {
    pub fn new(base: &str, key: &str) -> Radiko {
        Radiko { base: base.trim().trim_end_matches('/').to_string(), key: key.to_string() }
    }

    fn url(&self, path: &str, extra: &[(&str, String)]) -> String {
        let mut q: Vec<(&str, String)> = extra.to_vec();
        if !self.key.is_empty() {
            q.push(("k", self.key.clone()));
        }
        let qs = net::query(&q);
        if qs.is_empty() { format!("{}{path}", self.base) } else { format!("{}{path}?{qs}", self.base) }
    }

    fn get(&self, path: &str, extra: &[(&str, String)]) -> Result<Value, String> {
        let t = net::get_text_with(&self.url(path, extra), &[("X-Proxy-Key", &self.key)]).map_err(map_err)?;
        serde_json::from_str(&t).map_err(|e| format!("Bad answer from the Radiko server: {e}"))
    }

    /// Ok(()) when the server is up and has Radiko enabled.
    pub fn health(&self) -> Result<(), String> {
        let t = net::get_text(&format!("{}/health", self.base)).map_err(map_err)?;
        let v: Value = serde_json::from_str(&t).map_err(|_| "Radiko server unreachable".to_string())?;
        let ok = v.get("features").and_then(|f| f.get("radiko")).and_then(|r| r.as_bool()).unwrap_or(v.get("ok").and_then(|o| o.as_bool()).unwrap_or(false));
        if ok { Ok(()) } else { Err("Radiko server unreachable (Radiko is off on the server)".into()) }
    }

    pub fn area(&self) -> Result<String, String> {
        Ok(s(&self.get("/area", &[])?, "areaId"))
    }

    pub fn stations(&self, area: &str) -> Result<(String, Vec<RadikoStation>), String> {
        let extra: Vec<(&str, String)> = if area.is_empty() { vec![] } else { vec![("area", area.to_string())] };
        let v = self.get("/stations", &extra)?;
        let list = v
            .get("stations")
            .and_then(|a| a.as_array())
            .map(|a| {
                a.iter()
                    .map(|st| RadikoStation {
                        id: s(st, "id"),
                        name: s(st, "name"),
                        ascii_name: s(st, "asciiName"),
                        logo: s(st, "logo"),
                        area_id: s(st, "areaId"),
                        timefree: st.get("timefree").and_then(|b| b.as_bool()).unwrap_or(false),
                    })
                    .collect()
            })
            .unwrap_or_default();
        Ok((s(&v, "areaId"), list))
    }

    pub fn now(&self, area: &str) -> Result<std::collections::HashMap<String, Program>, String> {
        let extra: Vec<(&str, String)> = if area.is_empty() { vec![] } else { vec![("area", area.to_string())] };
        let v = self.get("/now", &extra)?;
        Ok(v.as_object().map(|o| o.iter().map(|(k, p)| (k.clone(), program(p))).collect()).unwrap_or_default())
    }

    pub fn schedule(&self, station: &str) -> Result<Vec<Program>, String> {
        let v = self.get(&format!("/schedule/{}", net::enc(station)), &[])?;
        Ok(v.as_array().map(|a| a.iter().map(program).collect()).unwrap_or_default())
    }

    pub fn live_url(&self, station: &str) -> String {
        self.url(&format!("/live/{}/playlist.m3u8", net::enc(station)), &[])
    }

    pub fn timefree_url(&self, station: &str, ft: &str, to: &str) -> String {
        self.url(&format!("/timefree/{}/playlist.m3u8", net::enc(station)), &[("ft", ft.to_string()), ("to", to.to_string())])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn radiko_urls_carry_key_as_query() {
        let r = Radiko::new("https://h/v1/radiko/", "KEY");
        assert_eq!(r.live_url("TBS"), "https://h/v1/radiko/live/TBS/playlist.m3u8?k=KEY");
        assert_eq!(
            r.timefree_url("TBS", "20261213130000", "20261213150000"),
            "https://h/v1/radiko/timefree/TBS/playlist.m3u8?ft=20261213130000&to=20261213150000&k=KEY"
        );
    }

    #[test]
    fn radiko_errors() {
        assert!(radiko_error_text(401, "invalid_proxy_key").unwrap().contains("key rejected"));
        assert!(radiko_error_text(451, "out-of-area").unwrap().contains("Japan"));
        assert!(radiko_error_text(403, "outside-area").unwrap().contains("area"));
        assert!(radiko_error_text(404, "x").is_none());
    }

    #[test]
    fn search_query() {
        let q = SearchQuery { name: "jazz fm".into(), country_code: "JP".into(), ..SearchQuery::popular() };
        let s = q.to_query();
        assert!(s.contains("name=jazz%20fm") && s.contains("countrycode=JP") && s.contains("order=clickcount"));
    }
}
