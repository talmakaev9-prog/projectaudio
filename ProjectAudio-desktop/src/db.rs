//! SQLite library: tracks, playlists, stations, podcasts, episodes,
//! recordings and saved positions. The database is the source of truth; the
//! UI reloads its lists when `version()` changes.

use rusqlite::{Connection, OptionalExtension, params};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use crate::config::now_ms;

#[derive(Clone)]
pub struct Db {
    conn: Arc<Mutex<Connection>>,
    version: Arc<AtomicU64>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Track {
    pub id: i64,
    pub path: String,
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    pub genre: Option<String>,
    pub track_no: Option<i64>,
    pub year: Option<i64>,
    pub duration_ms: Option<i64>,
    pub cover: Option<String>,
    pub size: i64,
    pub modified_ms: i64,
    pub play_count: i64,
    pub last_played_ms: Option<i64>,
    pub added_ms: i64,
}

impl Track {
    pub fn display_title(&self) -> String {
        self.title.clone().filter(|t| !t.is_empty()).unwrap_or_else(|| {
            Path::new(&self.path).file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default()
        })
    }
    pub fn display_artist(&self) -> String {
        self.artist.clone().filter(|t| !t.is_empty()).unwrap_or_else(|| "Unknown artist".into())
    }
    pub fn display_album(&self) -> String {
        self.album.clone().filter(|t| !t.is_empty()).unwrap_or_else(|| "Unknown album".into())
    }
}

#[derive(Clone, Debug, Default)]
pub struct Playlist {
    pub id: i64,
    pub name: String,
    pub count: i64,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Station {
    pub id: i64,
    /// radio_browser | radiko | custom
    pub source: String,
    pub uuid: String,
    pub name: String,
    pub stream_url: String,
    pub homepage: String,
    pub favicon: String,
    pub codec: String,
    pub bitrate: i64,
    pub country: String,
    pub language: String,
    pub tags: String,
    pub favorite: bool,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Podcast {
    pub id: i64,
    pub feed_url: String,
    pub title: String,
    pub author: String,
    pub artwork: String,
    pub description: String,
    pub categories: String,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Episode {
    pub id: i64,
    pub podcast_id: i64,
    pub guid: String,
    pub title: String,
    pub description: String,
    pub url: String,
    pub publish_ms: Option<i64>,
    pub duration_ms: Option<i64>,
    pub completed: bool,
    pub local_path: Option<String>,
    /// none | queued | downloading | paused | completed | failed
    pub status: String,
    pub downloaded: i64,
    pub total: Option<i64>,
    pub error: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Recording {
    pub id: i64,
    pub station: String,
    pub title: String,
    pub path: String,
    pub started_ms: i64,
    pub stopped_ms: Option<i64>,
    pub size: i64,
    pub status: String,
}

const SCHEMA: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS tracks (
  id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, title TEXT, artist TEXT, album TEXT, genre TEXT,
  track_no INTEGER, year INTEGER, duration_ms INTEGER, cover TEXT, size INTEGER NOT NULL DEFAULT 0,
  modified_ms INTEGER NOT NULL DEFAULT 0, play_count INTEGER NOT NULL DEFAULT 0, last_played_ms INTEGER,
  added_ms INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS playlists (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, created_ms INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS playlist_items (
  id INTEGER PRIMARY KEY, playlist_id INTEGER NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
  track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE, position INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS stations (
  id INTEGER PRIMARY KEY, source TEXT NOT NULL, uuid TEXT NOT NULL, name TEXT NOT NULL, stream_url TEXT NOT NULL DEFAULT '',
  homepage TEXT NOT NULL DEFAULT '', favicon TEXT NOT NULL DEFAULT '', codec TEXT NOT NULL DEFAULT '', bitrate INTEGER NOT NULL DEFAULT 0,
  country TEXT NOT NULL DEFAULT '', language TEXT NOT NULL DEFAULT '', tags TEXT NOT NULL DEFAULT '',
  favorite INTEGER NOT NULL DEFAULT 0, last_played_ms INTEGER, added_ms INTEGER NOT NULL DEFAULT 0, UNIQUE(source, uuid));
CREATE TABLE IF NOT EXISTS podcasts (
  id INTEGER PRIMARY KEY, feed_url TEXT NOT NULL UNIQUE, title TEXT NOT NULL DEFAULT '', author TEXT NOT NULL DEFAULT '',
  artwork TEXT NOT NULL DEFAULT '', description TEXT NOT NULL DEFAULT '', categories TEXT NOT NULL DEFAULT '', subscribed_ms INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS episodes (
  id INTEGER PRIMARY KEY, podcast_id INTEGER NOT NULL REFERENCES podcasts(id) ON DELETE CASCADE, guid TEXT NOT NULL,
  title TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', url TEXT NOT NULL, publish_ms INTEGER, duration_ms INTEGER,
  completed INTEGER NOT NULL DEFAULT 0, local_path TEXT, status TEXT NOT NULL DEFAULT 'none', downloaded INTEGER NOT NULL DEFAULT 0,
  total INTEGER, error TEXT, UNIQUE(podcast_id, guid));
CREATE TABLE IF NOT EXISTS recordings (
  id INTEGER PRIMARY KEY, station TEXT NOT NULL, title TEXT NOT NULL DEFAULT '', path TEXT NOT NULL UNIQUE,
  started_ms INTEGER NOT NULL DEFAULT 0, stopped_ms INTEGER, size INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT 'recording');
CREATE TABLE IF NOT EXISTS positions (key TEXT PRIMARY KEY, position_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL);
"#;

fn track_row(r: &rusqlite::Row) -> rusqlite::Result<Track> {
    Ok(Track {
        id: r.get(0)?,
        path: r.get(1)?,
        title: r.get(2)?,
        artist: r.get(3)?,
        album: r.get(4)?,
        genre: r.get(5)?,
        track_no: r.get(6)?,
        year: r.get(7)?,
        duration_ms: r.get(8)?,
        cover: r.get(9)?,
        size: r.get(10)?,
        modified_ms: r.get(11)?,
        play_count: r.get(12)?,
        last_played_ms: r.get(13)?,
        added_ms: r.get(14)?,
    })
}
const TRACK_COLS: &str = "id,path,title,artist,album,genre,track_no,year,duration_ms,cover,size,modified_ms,play_count,last_played_ms,added_ms";

fn station_row(r: &rusqlite::Row) -> rusqlite::Result<Station> {
    Ok(Station {
        id: r.get(0)?,
        source: r.get(1)?,
        uuid: r.get(2)?,
        name: r.get(3)?,
        stream_url: r.get(4)?,
        homepage: r.get(5)?,
        favicon: r.get(6)?,
        codec: r.get(7)?,
        bitrate: r.get(8)?,
        country: r.get(9)?,
        language: r.get(10)?,
        tags: r.get(11)?,
        favorite: r.get(12)?,
    })
}
const STATION_COLS: &str = "id,source,uuid,name,stream_url,homepage,favicon,codec,bitrate,country,language,tags,favorite";

fn episode_row(r: &rusqlite::Row) -> rusqlite::Result<Episode> {
    Ok(Episode {
        id: r.get(0)?,
        podcast_id: r.get(1)?,
        guid: r.get(2)?,
        title: r.get(3)?,
        description: r.get(4)?,
        url: r.get(5)?,
        publish_ms: r.get(6)?,
        duration_ms: r.get(7)?,
        completed: r.get(8)?,
        local_path: r.get(9)?,
        status: r.get(10)?,
        downloaded: r.get(11)?,
        total: r.get(12)?,
        error: r.get(13)?,
    })
}
const EPISODE_COLS: &str = "id,podcast_id,guid,title,description,url,publish_ms,duration_ms,completed,local_path,status,downloaded,total,error";

impl Db {
    pub fn open(path: &Path) -> rusqlite::Result<Db> {
        let conn = Connection::open(path)?;
        conn.execute_batch(SCHEMA)?;
        Ok(Db { conn: Arc::new(Mutex::new(conn)), version: Arc::new(AtomicU64::new(1)) })
    }

    pub fn in_memory() -> Db {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(SCHEMA).unwrap();
        Db { conn: Arc::new(Mutex::new(conn)), version: Arc::new(AtomicU64::new(1)) }
    }

    /// Bumped on every write; the UI reloads lists when it changes.
    pub fn version(&self) -> u64 {
        self.version.load(Ordering::Relaxed)
    }

    fn changed(&self) {
        self.version.fetch_add(1, Ordering::Relaxed);
    }

    fn with<T>(&self, f: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> rusqlite::Result<T> {
        let c = self.conn.lock().unwrap();
        f(&c)
    }

    fn write<T>(&self, f: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> rusqlite::Result<T> {
        let r = self.with(f);
        self.changed();
        r
    }

    // ------------------------------------------------------------- tracks

    pub fn tracks(&self) -> Vec<Track> {
        self.with(|c| {
            let mut s = c.prepare(&format!("SELECT {TRACK_COLS} FROM tracks"))?;
            s.query_map([], track_row)?.collect()
        })
        .unwrap_or_default()
    }

    pub fn track_by_path(&self, path: &str) -> Option<Track> {
        self.with(|c| c.query_row(&format!("SELECT {TRACK_COLS} FROM tracks WHERE path=?1"), [path], track_row).optional())
            .ok()
            .flatten()
    }

    /// Path → (size, modified) for incremental scans.
    pub fn track_stamps(&self) -> std::collections::HashMap<String, (i64, i64)> {
        self.with(|c| {
            let mut s = c.prepare("SELECT path,size,modified_ms FROM tracks")?;
            s.query_map([], |r| Ok((r.get::<_, String>(0)?, (r.get(1)?, r.get(2)?))))?.collect()
        })
        .unwrap_or_default()
    }

    pub fn upsert_tracks(&self, tracks: &[Track]) {
        let _ = self.write(|c| {
            let tx = c.unchecked_transaction()?;
            {
                let mut s = tx.prepare(
                    "INSERT INTO tracks (path,title,artist,album,genre,track_no,year,duration_ms,cover,size,modified_ms,added_ms)
                     VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)
                     ON CONFLICT(path) DO UPDATE SET title=?2,artist=?3,album=?4,genre=?5,track_no=?6,year=?7,duration_ms=?8,cover=?9,size=?10,modified_ms=?11",
                )?;
                for t in tracks {
                    s.execute(params![
                        t.path, t.title, t.artist, t.album, t.genre, t.track_no, t.year, t.duration_ms, t.cover, t.size, t.modified_ms,
                        if t.added_ms > 0 { t.added_ms } else { now_ms() }
                    ])?;
                }
            }
            tx.commit()
        });
    }

    pub fn delete_tracks(&self, paths: &[String]) {
        let _ = self.write(|c| {
            let tx = c.unchecked_transaction()?;
            for p in paths {
                tx.execute("DELETE FROM tracks WHERE path=?1", [p])?;
            }
            tx.commit()
        });
    }

    /// Keeps library rows (and playlist membership) when a file moves.
    pub fn move_path(&self, from: &str, to: &str) {
        let _ = self.write(|c| {
            c.execute("UPDATE tracks SET path=?2 WHERE path=?1", [from, to])?;
            c.execute("UPDATE episodes SET local_path=?2 WHERE local_path=?1", [from, to])?;
            c.execute("UPDATE recordings SET path=?2 WHERE path=?1", [from, to])?;
            Ok(())
        });
    }

    pub fn mark_played(&self, path: &str) {
        let _ = self.write(|c| c.execute("UPDATE tracks SET play_count=play_count+1,last_played_ms=?2 WHERE path=?1", params![path, now_ms()]));
    }

    // ---------------------------------------------------------- playlists

    pub fn playlists(&self) -> Vec<Playlist> {
        self.with(|c| {
            let mut s = c.prepare(
                "SELECT p.id,p.name,(SELECT COUNT(*) FROM playlist_items i WHERE i.playlist_id=p.id) FROM playlists p ORDER BY p.name COLLATE NOCASE",
            )?;
            s.query_map([], |r| Ok(Playlist { id: r.get(0)?, name: r.get(1)?, count: r.get(2)? }))?.collect()
        })
        .unwrap_or_default()
    }

    pub fn create_playlist(&self, name: &str) -> Option<i64> {
        self.write(|c| {
            c.execute("INSERT OR IGNORE INTO playlists (name,created_ms) VALUES (?1,?2)", params![name, now_ms()])?;
            c.query_row("SELECT id FROM playlists WHERE name=?1", [name], |r| r.get(0))
        })
        .ok()
    }

    pub fn rename_playlist(&self, id: i64, name: &str) -> bool {
        self.write(|c| c.execute("UPDATE playlists SET name=?2 WHERE id=?1", params![id, name])).is_ok()
    }

    pub fn delete_playlist(&self, id: i64) {
        let _ = self.write(|c| c.execute("DELETE FROM playlists WHERE id=?1", [id]));
    }

    pub fn playlist_tracks(&self, id: i64) -> Vec<(i64, Track)> {
        self.with(|c| {
            let cols: String = TRACK_COLS.split(',').map(|k| format!("t.{k}")).collect::<Vec<_>>().join(",");
            let mut s = c.prepare(&format!(
                "SELECT i.id,{cols} FROM playlist_items i JOIN tracks t ON t.id=i.track_id WHERE i.playlist_id=?1 ORDER BY i.position,i.id"
            ))?;
            s.query_map([id], |r| {
                let item: i64 = r.get(0)?;
                let t = Track {
                    id: r.get(1)?,
                    path: r.get(2)?,
                    title: r.get(3)?,
                    artist: r.get(4)?,
                    album: r.get(5)?,
                    genre: r.get(6)?,
                    track_no: r.get(7)?,
                    year: r.get(8)?,
                    duration_ms: r.get(9)?,
                    cover: r.get(10)?,
                    size: r.get(11)?,
                    modified_ms: r.get(12)?,
                    play_count: r.get(13)?,
                    last_played_ms: r.get(14)?,
                    added_ms: r.get(15)?,
                };
                Ok((item, t))
            })?
            .collect()
        })
        .unwrap_or_default()
    }

    pub fn add_to_playlist(&self, id: i64, track_ids: &[i64]) {
        let _ = self.write(|c| {
            let start: i64 = c.query_row("SELECT COALESCE(MAX(position),0)+1 FROM playlist_items WHERE playlist_id=?1", [id], |r| r.get(0))?;
            for (i, t) in track_ids.iter().enumerate() {
                c.execute("INSERT INTO playlist_items (playlist_id,track_id,position) VALUES (?1,?2,?3)", params![id, t, start + i as i64])?;
            }
            Ok(())
        });
    }

    pub fn remove_playlist_item(&self, item_id: i64) {
        let _ = self.write(|c| c.execute("DELETE FROM playlist_items WHERE id=?1", [item_id]));
    }

    /// Rewrites positions in the given order.
    pub fn reorder_playlist(&self, item_ids: &[i64]) {
        let _ = self.write(|c| {
            for (i, id) in item_ids.iter().enumerate() {
                c.execute("UPDATE playlist_items SET position=?2 WHERE id=?1", params![id, i as i64])?;
            }
            Ok(())
        });
    }

    // ----------------------------------------------------------- stations

    pub fn upsert_station(&self, s: &Station) -> i64 {
        self.write(|c| {
            c.execute(
                "INSERT INTO stations (source,uuid,name,stream_url,homepage,favicon,codec,bitrate,country,language,tags,added_ms)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)
                 ON CONFLICT(source,uuid) DO UPDATE SET name=?3,stream_url=?4,homepage=?5,favicon=?6,codec=?7,bitrate=?8,country=?9,language=?10,tags=?11",
                params![s.source, s.uuid, s.name, s.stream_url, s.homepage, s.favicon, s.codec, s.bitrate, s.country, s.language, s.tags, now_ms()],
            )?;
            c.query_row("SELECT id FROM stations WHERE source=?1 AND uuid=?2", [&s.source, &s.uuid], |r| r.get(0))
        })
        .unwrap_or(0)
    }

    pub fn station(&self, source: &str, uuid: &str) -> Option<Station> {
        self.with(|c| c.query_row(&format!("SELECT {STATION_COLS} FROM stations WHERE source=?1 AND uuid=?2"), [source, uuid], station_row).optional())
            .ok()
            .flatten()
    }

    pub fn set_favorite(&self, id: i64, fav: bool) {
        let _ = self.write(|c| c.execute("UPDATE stations SET favorite=?2 WHERE id=?1", params![id, fav]));
    }

    pub fn favorites(&self) -> Vec<Station> {
        self.stations_where("favorite=1 ORDER BY name COLLATE NOCASE")
    }

    pub fn custom_stations(&self) -> Vec<Station> {
        self.stations_where("source='custom' ORDER BY name COLLATE NOCASE")
    }

    fn stations_where(&self, w: &str) -> Vec<Station> {
        self.with(|c| {
            let mut s = c.prepare(&format!("SELECT {STATION_COLS} FROM stations WHERE {w}"))?;
            s.query_map([], station_row)?.collect()
        })
        .unwrap_or_default()
    }

    pub fn delete_station(&self, id: i64) {
        let _ = self.write(|c| c.execute("DELETE FROM stations WHERE id=?1", [id]));
    }

    // ----------------------------------------------------------- podcasts

    pub fn podcasts(&self) -> Vec<Podcast> {
        self.with(|c| {
            let mut s = c.prepare("SELECT id,feed_url,title,author,artwork,description,categories FROM podcasts ORDER BY title COLLATE NOCASE")?;
            s.query_map([], |r| {
                Ok(Podcast {
                    id: r.get(0)?,
                    feed_url: r.get(1)?,
                    title: r.get(2)?,
                    author: r.get(3)?,
                    artwork: r.get(4)?,
                    description: r.get(5)?,
                    categories: r.get(6)?,
                })
            })?
            .collect()
        })
        .unwrap_or_default()
    }

    pub fn podcast_by_feed(&self, feed: &str) -> Option<Podcast> {
        self.podcasts().into_iter().find(|p| p.feed_url == feed)
    }

    /// Follows (or refreshes) a show and merges its episodes.
    pub fn save_podcast(&self, p: &Podcast, episodes: &[Episode]) -> i64 {
        self.write(|c| {
            let tx = c.unchecked_transaction()?;
            tx.execute(
                "INSERT INTO podcasts (feed_url,title,author,artwork,description,categories,subscribed_ms) VALUES (?1,?2,?3,?4,?5,?6,?7)
                 ON CONFLICT(feed_url) DO UPDATE SET title=?2,author=?3,artwork=?4,description=?5,categories=?6",
                params![p.feed_url, p.title, p.author, p.artwork, p.description, p.categories, now_ms()],
            )?;
            let id: i64 = tx.query_row("SELECT id FROM podcasts WHERE feed_url=?1", [&p.feed_url], |r| r.get(0))?;
            {
                let mut s = tx.prepare(
                    "INSERT INTO episodes (podcast_id,guid,title,description,url,publish_ms,duration_ms) VALUES (?1,?2,?3,?4,?5,?6,?7)
                     ON CONFLICT(podcast_id,guid) DO UPDATE SET title=?3,description=?4,url=?5,publish_ms=?6,duration_ms=?7",
                )?;
                for e in episodes {
                    s.execute(params![id, e.guid, e.title, e.description, e.url, e.publish_ms, e.duration_ms])?;
                }
            }
            tx.commit()?;
            Ok(id)
        })
        .unwrap_or(0)
    }

    pub fn unfollow(&self, id: i64) {
        let _ = self.write(|c| c.execute("DELETE FROM podcasts WHERE id=?1", [id]));
    }

    pub fn episodes(&self, podcast_id: i64) -> Vec<Episode> {
        self.episodes_where("podcast_id=?1 ORDER BY publish_ms DESC", podcast_id)
    }

    pub fn downloaded_episodes(&self) -> Vec<Episode> {
        self.episodes_where("(status!='none' OR ?1=0) AND status!='none' ORDER BY publish_ms DESC", 0)
    }

    pub fn episode(&self, id: i64) -> Option<Episode> {
        self.episodes_where("id=?1", id).into_iter().next()
    }

    fn episodes_where(&self, w: &str, arg: i64) -> Vec<Episode> {
        self.with(|c| {
            let mut s = c.prepare(&format!("SELECT {EPISODE_COLS} FROM episodes WHERE {w}"))?;
            s.query_map([arg], episode_row)?.collect()
        })
        .unwrap_or_default()
    }

    pub fn set_completed(&self, id: i64, done: bool) {
        let _ = self.write(|c| c.execute("UPDATE episodes SET completed=?2 WHERE id=?1", params![id, done]));
    }

    pub fn set_download(&self, id: i64, status: &str, downloaded: i64, total: Option<i64>, path: Option<&str>, error: Option<&str>) {
        let _ = self.write(|c| {
            c.execute(
                "UPDATE episodes SET status=?2,downloaded=?3,total=COALESCE(?4,total),local_path=COALESCE(?5,local_path),error=?6 WHERE id=?1",
                params![id, status, downloaded, total, path, error],
            )
        });
    }

    pub fn clear_download(&self, id: i64) {
        let _ = self.write(|c| c.execute("UPDATE episodes SET status='none',downloaded=0,local_path=NULL,error=NULL WHERE id=?1", [id]));
    }

    // --------------------------------------------------------- recordings

    pub fn add_recording(&self, station: &str, title: &str, path: &str) -> i64 {
        self.write(|c| {
            c.execute(
                "INSERT OR REPLACE INTO recordings (station,title,path,started_ms,status) VALUES (?1,?2,?3,?4,'recording')",
                params![station, title, path, now_ms()],
            )?;
            Ok(c.last_insert_rowid())
        })
        .unwrap_or(0)
    }

    /// `path` is the final file name: the recorder only learns the extension once audio arrives.
    pub fn finish_recording(&self, id: i64, path: &str, size: i64, status: &str) {
        let _ = self.write(|c| c.execute("UPDATE recordings SET stopped_ms=?2,size=?3,status=?4,path=?5 WHERE id=?1", params![id, now_ms(), size, status, path]));
    }

    pub fn recordings(&self) -> Vec<Recording> {
        self.with(|c| {
            let mut s = c.prepare("SELECT id,station,title,path,started_ms,stopped_ms,size,status FROM recordings ORDER BY started_ms DESC")?;
            s.query_map([], |r| {
                Ok(Recording {
                    id: r.get(0)?,
                    station: r.get(1)?,
                    title: r.get(2)?,
                    path: r.get(3)?,
                    started_ms: r.get(4)?,
                    stopped_ms: r.get(5)?,
                    size: r.get(6)?,
                    status: r.get(7)?,
                })
            })?
            .collect()
        })
        .unwrap_or_default()
    }

    pub fn delete_recording(&self, id: i64) {
        let _ = self.write(|c| c.execute("DELETE FROM recordings WHERE id=?1", [id]));
    }

    // ---------------------------------------------------------- positions

    pub fn position(&self, key: &str) -> Option<f64> {
        self.with(|c| c.query_row("SELECT position_ms FROM positions WHERE key=?1", [key], |r| r.get::<_, i64>(0)).optional())
            .ok()
            .flatten()
            .map(|ms| ms as f64 / 1000.0)
    }

    /// Positions don't bump the version: nothing on screen lists them.
    pub fn save_position(&self, key: &str, secs: f64) {
        let _ = self.with(|c| {
            c.execute(
                "INSERT INTO positions (key,position_ms,updated_ms) VALUES (?1,?2,?3) ON CONFLICT(key) DO UPDATE SET position_ms=?2,updated_ms=?3",
                params![key, (secs * 1000.0) as i64, now_ms()],
            )
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tracks_and_playlists() {
        let db = Db::in_memory();
        db.upsert_tracks(&[Track { path: "/a.mp3".into(), title: Some("A".into()), ..Default::default() }]);
        let t = db.track_by_path("/a.mp3").unwrap();
        let p = db.create_playlist("Mix").unwrap();
        db.add_to_playlist(p, &[t.id, t.id]);
        assert_eq!(db.playlist_tracks(p).len(), 2);
        db.move_path("/a.mp3", "/b.mp3");
        assert_eq!(db.playlist_tracks(p)[0].1.path, "/b.mp3");
        db.delete_tracks(&["/b.mp3".into()]);
        assert_eq!(db.playlist_tracks(p).len(), 0);
    }

    #[test]
    fn podcasts_merge() {
        let db = Db::in_memory();
        let p = Podcast { feed_url: "https://f".into(), title: "Show".into(), ..Default::default() };
        let e = Episode { guid: "g1".into(), title: "Ep".into(), url: "https://a.mp3".into(), ..Default::default() };
        let id = db.save_podcast(&p, &[e.clone()]);
        let ep = db.episodes(id)[0].clone();
        db.set_download(ep.id, "completed", 10, Some(10), Some("/x.mp3"), None);
        db.save_podcast(&p, &[e]);
        let ep = db.episode(ep.id).unwrap();
        assert_eq!(ep.local_path.as_deref(), Some("/x.mp3"));
        assert_eq!(db.downloaded_episodes().len(), 1);
    }

    #[test]
    fn positions() {
        let db = Db::in_memory();
        db.save_position("episode:1", 12.5);
        assert_eq!(db.position("episode:1"), Some(12.5));
    }
}
