//! Files: browse app and music folders, play, rename, new folder, copy,
//! move, delete with Undo. Changes follow into the library and the queue.

use egui::RichText;
use std::collections::HashSet;
use std::path::{Path, PathBuf};

use crate::app::{App, file_source};
use crate::config::{human_bytes, is_audio_file};
use crate::files::{self, Entry};

#[derive(Clone, Copy, PartialEq, Eq, Default)]
enum Sort {
    #[default]
    Name,
    Size,
    Date,
}

#[derive(Default)]
pub struct FilesUi {
    dir: Option<PathBuf>,
    entries: Vec<Entry>,
    error: Option<String>,
    pub dirty: bool,
    selected: HashSet<PathBuf>,
    search: String,
    audio_only: bool,
    sort: Sort,
    rename: Option<(PathBuf, String)>,
    new_folder: Option<String>,
    sizes: Vec<(String, PathBuf, Option<u64>)>,
}

fn roots(app: &App) -> Vec<(String, PathBuf)> {
    let s = &app.settings;
    let mut v = vec![
        ("Music".to_string(), s.music_dir()),
        ("YouTube".to_string(), s.youtube_dir()),
        ("SoundCloud".to_string(), s.soundcloud_dir()),
        ("Podcasts".to_string(), s.podcasts_dir()),
        ("Recordings".to_string(), s.recordings_dir()),
    ];
    for f in &s.scan_folders {
        v.push((f.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| f.display().to_string()), f.clone()));
    }
    if let Some(h) = directories::BaseDirs::new() {
        v.push(("Home".into(), h.home_dir().to_path_buf()));
    }
    #[cfg(windows)]
    for c in b'C'..=b'Z' {
        let p = PathBuf::from(format!("{}:\\", c as char));
        if p.exists() {
            v.push((format!("Drive {}:", c as char), p));
        }
    }
    v
}

fn open_dir(app: &mut App, p: PathBuf) {
    app.files.selected.clear();
    app.files.search.clear();
    match files::list(&p) {
        Ok(e) => {
            app.files.entries = e;
            app.files.error = None;
        }
        Err(e) => {
            app.files.entries.clear();
            app.files.error = Some(e);
        }
    }
    app.files.dir = Some(p);
    app.files.dirty = false;
}

/// Library, podcast downloads, recordings and queue follow moved files.
fn moved(app: &mut App, pairs: &[(PathBuf, PathBuf)]) {
    for (from, to) in pairs {
        let (f, t) = (from.to_string_lossy().to_string(), to.to_string_lossy().to_string());
        app.db.move_path(&f, &t);
        for s in app.player.queue.iter_mut() {
            if s.key == format!("track:{f}") || s.key == format!("file:{f}") {
                s.key = s.key.replacen(&f, &t, 1);
                s.uri = t.clone();
            }
        }
    }
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    if app.files.dir.is_none() {
        let p = app.settings.storage_dir.clone();
        let _ = std::fs::create_dir_all(&p);
        open_dir(app, p);
    }
    if app.files.dirty {
        let d = app.files.dir.clone().unwrap();
        let sel = std::mem::take(&mut app.files.selected);
        open_dir(app, d);
        app.files.selected = sel.into_iter().filter(|p| p.exists()).collect();
    }
    let dir = app.files.dir.clone().unwrap();
    ui.horizontal(|ui| {
        ui.heading("Files");
        ui.add_space(8.0);
        egui::ComboBox::from_id_salt("roots").selected_text("Places").show_ui(ui, |ui| {
            for (name, p) in roots(app) {
                if ui.selectable_label(dir == p, format!("{name}  ·  {}", p.display())).clicked() {
                    open_dir(app, p);
                }
            }
        });
        if ui.button("⬆ Up").clicked() {
            if let Some(p) = dir.parent() {
                open_dir(app, p.to_path_buf());
            }
        }
        if ui.button("⟳").clicked() {
            app.files.dirty = true;
        }
        if ui.button("Folder sizes").clicked() {
            app.files.sizes = roots(app).into_iter().take(5).map(|(n, p)| (n, p, None)).collect();
            let list: Vec<PathBuf> = app.files.sizes.iter().map(|s| s.1.clone()).collect();
            app.bg(move || list.iter().map(|p| files::dir_size(p)).collect::<Vec<_>>(), |app, sizes| {
                for (s, n) in app.files.sizes.iter_mut().zip(sizes) {
                    s.2 = Some(n);
                }
            });
        }
    });
    // Breadcrumb
    ui.horizontal_wrapped(|ui| {
        let mut acc = PathBuf::new();
        for c in dir.components() {
            acc.push(c);
            let label = c.as_os_str().to_string_lossy().to_string();
            if ui.link(if label.is_empty() { "/".into() } else { label }).clicked() {
                let p = acc.clone();
                open_dir(app, p);
                return;
            }
            ui.label("›");
        }
    });
    if !app.files.sizes.is_empty() {
        ui.horizontal_wrapped(|ui| {
            for (n, _, s) in &app.files.sizes {
                ui.label(RichText::new(format!("{n}: {}", s.map(human_bytes).unwrap_or_else(|| "…".into()))).small());
            }
        });
    }
    let sel: Vec<PathBuf> = app.files.selected.iter().cloned().collect();
    ui.horizontal(|ui| {
        crate::ui::search_box(ui, &mut app.files.search, "Search in this folder");
        ui.checkbox(&mut app.files.audio_only, "Audio only");
        egui::ComboBox::from_id_salt("fsort")
            .selected_text(match app.files.sort {
                Sort::Name => "Name",
                Sort::Size => "Size",
                Sort::Date => "Date",
            })
            .show_ui(ui, |ui| {
                ui.selectable_value(&mut app.files.sort, Sort::Name, "Name");
                ui.selectable_value(&mut app.files.sort, Sort::Size, "Size");
                ui.selectable_value(&mut app.files.sort, Sort::Date, "Date");
            });
        if ui.button("New folder").clicked() {
            app.files.new_folder = Some(String::new());
        }
        if !sel.is_empty() {
            ui.separator();
            ui.label(format!("{} selected", sel.len()));
            actions(app, ui, &sel, &dir);
        }
    });
    if let Some(name) = &mut app.files.new_folder {
        let mut done = false;
        ui.horizontal(|ui| {
            ui.text_edit_singleline(name);
            if ui.button("Create").clicked() {
                done = true;
            }
        });
        if done {
            let n = name.clone();
            app.files.new_folder = None;
            if let Err(e) = files::new_folder(&dir, &n) {
                app.toast(e);
            }
            app.files.dirty = true;
        }
    }
    ui.separator();
    if let Some(e) = app.files.error.clone() {
        ui.label(RichText::new(e).color(egui::Color32::from_rgb(230, 100, 90)));
        return;
    }
    let q = app.files.search.to_lowercase();
    let mut list: Vec<Entry> = app
        .files
        .entries
        .iter()
        .filter(|e| q.is_empty() || e.name.to_lowercase().contains(&q))
        .filter(|e| !app.files.audio_only || e.is_dir || is_audio_file(&e.path))
        .cloned()
        .collect();
    match app.files.sort {
        Sort::Name => {}
        Sort::Size => list.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(b.size.cmp(&a.size))),
        Sort::Date => list.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(b.modified.cmp(&a.modified))),
    }
    let audio: Vec<PathBuf> = list.iter().filter(|e| !e.is_dir && is_audio_file(&e.path)).map(|e| e.path.clone()).collect();
    let (esc, all) = ui.input(|i| (i.key_pressed(egui::Key::Escape), i.modifiers.command && i.key_pressed(egui::Key::A)));
    if !ui.ctx().egui_wants_keyboard_input() {
        if esc {
            app.files.selected.clear();
        }
        if all {
            app.files.selected = list.iter().map(|e| e.path.clone()).collect();
        }
    }
    egui::ScrollArea::vertical().show_rows(ui, 26.0, list.len(), |ui, range| {
        for e in &list[range] {
            let selected = app.files.selected.contains(&e.path);
            if let Some((p, name)) = &mut app.files.rename {
                if *p == e.path {
                    let mut commit = false;
                    ui.horizontal(|ui| {
                        let r = ui.text_edit_singleline(name);
                        commit = ui.button("Rename").clicked() || (r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)));
                    });
                    if commit {
                        let (p, n) = (p.clone(), name.clone());
                        app.files.rename = None;
                        match files::rename(&p, &n) {
                            Ok(to) => {
                                let pairs = if p.is_dir() || to.is_dir() { vec![] } else { vec![(p, to)] };
                                moved(app, &pairs);
                                app.files.dirty = true;
                            }
                            Err(err) => app.toast(err),
                        }
                    }
                    continue;
                }
            }
            let icon = if e.is_dir { "🗀" } else if is_audio_file(&e.path) { "♪" } else { "🗋" };
            let r = ui
                .horizontal(|ui| {
                    let t = RichText::new(format!("{icon}  {}", e.name));
                    ui.add(egui::Label::new(if selected { t.color(crate::ui::accent(ui)) } else { t }).selectable(false).truncate());
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.label(RichText::new(crate::ui::date_time(e.modified)).small().weak());
                        if !e.is_dir {
                            ui.label(RichText::new(human_bytes(e.size)).small().weak());
                        }
                    });
                })
                .response
                .interact(egui::Sense::click());
            if r.clicked() {
                let m = ui.input(|i| i.modifiers);
                if m.command {
                    if !app.files.selected.remove(&e.path) {
                        app.files.selected.insert(e.path.clone());
                    }
                } else {
                    app.files.selected.clear();
                    app.files.selected.insert(e.path.clone());
                }
            }
            if r.double_clicked() {
                if e.is_dir {
                    open_dir(app, e.path.clone());
                    return;
                } else if is_audio_file(&e.path) {
                    let i = audio.iter().position(|p| p == &e.path).unwrap_or(0);
                    let srcs = audio.iter().map(|p| file_source(&app.db, p)).collect();
                    app.play(srcs, i);
                } else {
                    let _ = open::that_detached(&e.path);
                }
            }
            r.context_menu(|ui| {
                let targets: Vec<PathBuf> = if selected && app.files.selected.len() > 1 { app.files.selected.iter().cloned().collect() } else { vec![e.path.clone()] };
                actions(app, ui, &targets, &dir);
                if targets.len() == 1 && ui.button("Rename").clicked() {
                    let stem = if e.is_dir { e.name.clone() } else { Path::new(&e.name).file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default() };
                    app.files.rename = Some((e.path.clone(), stem));
                    ui.close();
                }
                if ui.button("Show in system file manager").clicked() {
                    crate::ui::reveal(&e.path);
                    ui.close();
                }
            });
        }
    });
}

fn actions(app: &mut App, ui: &mut egui::Ui, targets: &[PathBuf], _dir: &Path) {
    let audio: Vec<PathBuf> = targets.iter().filter(|p| p.is_file() && is_audio_file(p)).cloned().collect();
    if !audio.is_empty() {
        if ui.button("▶ Play").clicked() {
            let srcs = audio.iter().map(|p| file_source(&app.db, p)).collect();
            app.play(srcs, 0);
            ui.close();
        }
        if ui.button("Play next").clicked() {
            let srcs = audio.iter().map(|p| file_source(&app.db, p)).collect();
            app.play_next(srcs);
            ui.close();
        }
        if ui.button("Add to queue").clicked() {
            let srcs = audio.iter().map(|p| file_source(&app.db, p)).collect();
            app.enqueue(srcs);
            ui.close();
        }
    }
    if ui.button("Copy to…").clicked() {
        ui.close();
        if let Some(to) = rfd::FileDialog::new().set_directory(app.settings.storage_dir.clone()).pick_folder() {
            match files::copy_into(targets, &to) {
                Ok(pairs) => {
                    let new: Vec<PathBuf> = pairs.into_iter().map(|p| p.1).collect();
                    let (db, all) = (app.db.clone(), new.clone());
                    app.bg(
                        move || {
                            let files: Vec<PathBuf> = all.iter().flat_map(|p| walkdir::WalkDir::new(p).into_iter().flatten().map(|e| e.into_path())).collect();
                            crate::scanner::index_files(&db, &files)
                        },
                        |_, _| {},
                    );
                    app.toast(format!("Copied {}", new.len()));
                }
                Err(e) => app.toast(e),
            }
            app.files.dirty = true;
        }
    }
    if ui.button("Move to…").clicked() {
        ui.close();
        if let Some(to) = rfd::FileDialog::new().set_directory(app.settings.storage_dir.clone()).pick_folder() {
            match files::move_into(targets, &to) {
                Ok(pairs) => {
                    moved(app, &pairs);
                    app.toast(format!("Moved {}", targets.len()));
                }
                Err(e) => app.toast(e),
            }
            app.files.selected.clear();
            app.files.dirty = true;
        }
    }
    if ui.button(RichText::new("Delete").color(egui::Color32::from_rgb(230, 100, 90))).clicked() {
        ui.close();
        let all: Vec<PathBuf> = targets.to_vec();
        // Files inside folders leave the library too.
        let inner: Vec<String> =
            all.iter().filter(|p| p.is_dir()).flat_map(|p| walkdir::WalkDir::new(p).into_iter().flatten().filter(|e| e.file_type().is_file()).map(|e| e.path().to_string_lossy().to_string())).collect();
        app.db.delete_tracks(&inner);
        crate::ui::music::delete_tracks(app, all);
        app.files.selected.clear();
    }
}
