//! File manager operations: never overwrite, cross-volume move = copy +
//! verify + delete, delete through a hidden trash folder so it can be undone.

use std::path::{Path, PathBuf};

use crate::podcasts::unique_path;

pub const TRASH: &str = ".pa-trash";

#[derive(Clone, Debug)]
pub struct Entry {
    pub path: PathBuf,
    pub name: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: i64,
}

pub fn list(dir: &Path) -> Result<Vec<Entry>, String> {
    let rd = std::fs::read_dir(dir).map_err(|e| format!("Can't open this folder: {e}"))?;
    purge_trash(dir);
    let mut v: Vec<Entry> = rd
        .flatten()
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().to_string();
            if name.starts_with('.') {
                return None;
            }
            let m = e.metadata().ok()?;
            Some(Entry {
                path: e.path(),
                name,
                is_dir: m.is_dir(),
                size: if m.is_dir() { 0 } else { m.len() },
                modified: m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_millis() as i64).unwrap_or(0),
            })
        })
        .collect();
    v.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.to_lowercase().cmp(&b.name.to_lowercase())));
    Ok(v)
}

pub fn dir_size(p: &Path) -> u64 {
    walkdir::WalkDir::new(p).into_iter().flatten().filter_map(|e| e.metadata().ok()).filter(|m| m.is_file()).map(|m| m.len()).sum()
}

/// Renames keeping the extension; returns the new path.
pub fn rename(p: &Path, new_stem: &str) -> Result<PathBuf, String> {
    let name = crate::config::safe_name(new_stem);
    let target = match p.extension() {
        Some(ext) if p.is_file() => p.with_file_name(format!("{name}.{}", ext.to_string_lossy())),
        _ => p.with_file_name(name),
    };
    if target == p {
        return Ok(target);
    }
    if target.exists() {
        return Err("A file with that name already exists".into());
    }
    std::fs::rename(p, &target).map_err(|e| e.to_string())?;
    Ok(target)
}

pub fn new_folder(dir: &Path, name: &str) -> Result<PathBuf, String> {
    let p = unique_path(&dir.join(crate::config::safe_name(name)));
    std::fs::create_dir_all(&p).map_err(|e| e.to_string())?;
    Ok(p)
}

fn copy_any(from: &Path, to: &Path) -> Result<(), String> {
    if from.is_dir() {
        std::fs::create_dir_all(to).map_err(|e| e.to_string())?;
        for e in std::fs::read_dir(from).map_err(|e| e.to_string())?.flatten() {
            copy_any(&e.path(), &to.join(e.file_name()))?;
        }
        Ok(())
    } else {
        let n = std::fs::copy(from, to).map_err(|e| e.to_string())?;
        if n != std::fs::metadata(from).map(|m| m.len()).unwrap_or(n) {
            let _ = std::fs::remove_file(to);
            return Err("Copy was incomplete".into());
        }
        Ok(())
    }
}

/// Copies into `dir`; returns (from, to) pairs.
pub fn copy_into(items: &[PathBuf], dir: &Path) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    let mut out = vec![];
    for p in items {
        let to = unique_path(&dir.join(p.file_name().ok_or("bad name")?));
        if to.starts_with(p) {
            return Err("Can't copy a folder into itself".into());
        }
        copy_any(p, &to)?;
        out.push((p.clone(), to));
    }
    Ok(out)
}

/// Moves into `dir`; returns (from, to) pairs. Folders map every file inside.
pub fn move_into(items: &[PathBuf], dir: &Path) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    let mut out = vec![];
    for p in items {
        let to = unique_path(&dir.join(p.file_name().ok_or("bad name")?));
        if to.starts_with(p) {
            return Err("Can't move a folder into itself".into());
        }
        let files: Vec<PathBuf> = if p.is_dir() { walkdir::WalkDir::new(p).into_iter().flatten().filter(|e| e.file_type().is_file()).map(|e| e.into_path()).collect() } else { vec![p.clone()] };
        if std::fs::rename(p, &to).is_err() {
            copy_any(p, &to)?;
            if p.is_dir() { std::fs::remove_dir_all(p) } else { std::fs::remove_file(p) }.map_err(|e| e.to_string())?;
        }
        for f in files {
            let rel = f.strip_prefix(p).unwrap_or(Path::new(""));
            let nt = if rel.as_os_str().is_empty() { to.clone() } else { to.join(rel) };
            out.push((f, nt));
        }
    }
    Ok(out)
}

/// Moves items into `.pa-trash` beside them. Returns (original, stashed).
pub fn stash(items: &[PathBuf]) -> Result<Vec<(PathBuf, PathBuf)>, String> {
    let mut out = vec![];
    for p in items {
        let dir = p.parent().ok_or("bad path")?.join(TRASH);
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        hide(&dir);
        let to = unique_path(&dir.join(p.file_name().ok_or("bad name")?));
        std::fs::rename(p, &to).map_err(|e| format!("Couldn't delete {}: {e}", p.display()))?;
        out.push((p.clone(), to));
    }
    Ok(out)
}

pub fn restore(stashed: &[(PathBuf, PathBuf)]) {
    for (orig, st) in stashed {
        let _ = std::fs::rename(st, unique_path(orig));
    }
}

pub fn purge(stashed: &[(PathBuf, PathBuf)]) {
    for (_, st) in stashed {
        let _ = if st.is_dir() { std::fs::remove_dir_all(st) } else { std::fs::remove_file(st) };
        if let Some(d) = st.parent() {
            let _ = std::fs::remove_dir(d);
        }
    }
}

/// Leftovers from a crash during the undo window.
pub fn purge_trash(dir: &Path) {
    let t = dir.join(TRASH);
    if t.is_dir() {
        let _ = std::fs::remove_dir_all(t);
    }
}

#[cfg(windows)]
fn hide(p: &Path) {
    let _ = std::process::Command::new("attrib").arg("+h").arg(p).status();
}
#[cfg(not(windows))]
fn hide(_: &Path) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ops() {
        let d = std::env::temp_dir().join(format!("pa-files-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join("sub")).unwrap();
        std::fs::write(d.join("a.mp3"), b"x").unwrap();
        let r = rename(&d.join("a.mp3"), "b").unwrap();
        assert_eq!(r, d.join("b.mp3"));
        let c = copy_into(&[r.clone()], &d).unwrap();
        assert_eq!(c[0].1, d.join("b (2).mp3"));
        let m = move_into(&[c[0].1.clone()], &d.join("sub")).unwrap();
        assert!(m[0].1.exists());
        let s = stash(&[r.clone()]).unwrap();
        assert!(!r.exists());
        restore(&s);
        assert!(r.exists());
        let s = stash(&[r.clone()]).unwrap();
        purge(&s);
        assert!(!r.exists() && !d.join(TRASH).exists());
        let _ = std::fs::remove_dir_all(&d);
    }
}
