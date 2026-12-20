//! Music: Songs, Albums, Artists, Folders, Playlists, Duplicates.

use egui::RichText;
use egui_extras::{Column, TableBuilder};
use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};

use crate::app::{App, track_source};
use crate::config::fmt_time;
use crate::db::Track;
use crate::scanner::DupGroup;

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum View {
    #[default]
    Songs,
    Albums,
    Artists,
    Folders,
    Playlists,
}

#[derive(Clone, Copy, PartialEq, Eq, Default, Debug)]
pub enum Sort {
    #[default]
    Title,
    Artist,
    Album,
    Added,
    Length,
    Plays,
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum Filter {
    #[default]
    All,
    YouTube,
    SoundCloud,
    ThisMonth,
    NeverPlayed,
}

#[derive(Default)]
pub struct MusicUi {
    pub view: View,
    search: String,
    sort: Sort,
    desc: bool,
    filter: Filter,
    selected: HashSet<i64>,
    anchor: Option<usize>,
    open_group: Option<String>,
    open_playlist: Option<i64>,
    new_playlist: String,
    pending_playlist_tracks: Option<Vec<i64>>,
    rename: Option<(i64, String)>,
    details: Option<Track>,
    dups: Option<Vec<DupGroup>>,
    dup_selected: HashSet<String>,
    dups_loading: bool,
}

pub enum Act {
    Play(Vec<Track>, usize),
    PlayNext(Vec<Track>),
    Enqueue(Vec<Track>),
    AddToPlaylist(i64, Vec<i64>),
    NewPlaylist(Vec<i64>),
    Delete(Vec<Track>),
    Details(Track),
    Reveal(String),
    RemoveItem(i64),
    MoveItem(usize, i32),
}

/// Pure view: search, filter, sort.
pub fn apply_view(tracks: &[Track], search: &str, filter: Filter, sort: Sort, desc: bool) -> Vec<Track> {
    let q = search.trim().to_lowercase();
    let month_ago = crate::config::now_ms() - 30 * 24 * 3600 * 1000;
    let mut v: Vec<Track> = tracks
        .iter()
        .filter(|t| {
            q.is_empty()
                || t.display_title().to_lowercase().contains(&q)
                || t.display_artist().to_lowercase().contains(&q)
                || t.display_album().to_lowercase().contains(&q)
        })
        .filter(|t| match filter {
            Filter::All => true,
            Filter::YouTube => t.path.contains("YouTube"),
            Filter::SoundCloud => t.path.contains("SoundCloud"),
            Filter::ThisMonth => t.added_ms >= month_ago,
            Filter::NeverPlayed => t.play_count == 0,
        })
        .cloned()
        .collect();
    let key = |t: &Track| t.display_title().to_lowercase();
    match sort {
        Sort::Title => v.sort_by_key(key),
        Sort::Artist => v.sort_by(|a, b| a.display_artist().to_lowercase().cmp(&b.display_artist().to_lowercase()).then(key(a).cmp(&key(b)))),
        Sort::Album => v.sort_by(|a, b| a.display_album().to_lowercase().cmp(&b.display_album().to_lowercase()).then(a.track_no.cmp(&b.track_no))),
        Sort::Added => v.sort_by_key(|t| std::cmp::Reverse(t.added_ms)),
        Sort::Length => v.sort_by_key(|t| t.duration_ms.unwrap_or(0)),
        Sort::Plays => v.sort_by_key(|t| std::cmp::Reverse(t.play_count)),
    }
    if desc {
        v.reverse();
    }
    v
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    let mut acts: Vec<Act> = vec![];
    ui.horizontal(|ui| {
        ui.heading("Music");
        ui.add_space(12.0);
        for (v, l) in [(View::Songs, "Songs"), (View::Albums, "Albums"), (View::Artists, "Artists"), (View::Folders, "Folders"), (View::Playlists, "Playlists")] {
            if ui.selectable_label(app.music.view == v, l).clicked() {
                app.music.view = v;
                app.music.open_group = None;
                app.music.open_playlist = None;
            }
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.menu_button("•••", |ui| {
                if ui.button("Rescan library").clicked() {
                    app.start_scan();
                    ui.close();
                }
                if ui.button("Find duplicates…").clicked() {
                    find_dups(app);
                    ui.close();
                }
                if ui.button("Music folders…").clicked() {
                    app.tab = crate::app::Tab::Settings;
                    ui.close();
                }
            });
            if ui.button("⬇ Download").on_hover_text("YouTube").clicked() {
                app.tab = crate::app::Tab::Downloads;
            }
            if ui.button("Rescan").clicked() {
                app.start_scan();
            }
        });
    });
    ui.separator();
    if app.tracks.is_empty() && app.music.view != View::Playlists {
        if app.scanning.is_some() {
            crate::ui::empty(ui, "Scanning your music…", "Songs show up here when the scan finishes.");
        } else {
            crate::ui::empty(ui, "No songs yet", "Add music folders in Settings, or download from YouTube.");
        }
        return;
    }
    match app.music.view {
        View::Songs => {
            toolbar(app, ui);
            let list = apply_view(&app.tracks, &app.music.search, app.music.filter, app.music.sort, app.music.desc);
            table(app, ui, &list, None, &mut acts);
        }
        View::Albums | View::Artists | View::Folders => groups(app, ui, &mut acts),
        View::Playlists => playlists(app, ui, &mut acts),
    }
    apply(app, acts);
}

fn toolbar(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        crate::ui::search_box(ui, &mut app.music.search, "Search songs, artists, albums");
        egui::ComboBox::from_id_salt("filter")
            .selected_text(match app.music.filter {
                Filter::All => "All songs",
                Filter::YouTube => "YouTube",
                Filter::SoundCloud => "SoundCloud",
                Filter::ThisMonth => "Added this month",
                Filter::NeverPlayed => "Never played",
            })
            .show_ui(ui, |ui| {
                ui.selectable_value(&mut app.music.filter, Filter::All, "All songs");
                ui.selectable_value(&mut app.music.filter, Filter::YouTube, "YouTube");
                ui.selectable_value(&mut app.music.filter, Filter::SoundCloud, "SoundCloud");
                ui.selectable_value(&mut app.music.filter, Filter::ThisMonth, "Added this month");
                ui.selectable_value(&mut app.music.filter, Filter::NeverPlayed, "Never played");
            });
        egui::ComboBox::from_id_salt("sort").selected_text(format!("Sort: {:?}{}", app.music.sort, if app.music.desc { " ↓" } else { "" })).show_ui(ui, |ui| {
            for s in [Sort::Title, Sort::Artist, Sort::Album, Sort::Added, Sort::Length, Sort::Plays] {
                if ui.selectable_label(app.music.sort == s, format!("{s:?}")).clicked() {
                    if app.music.sort == s {
                        app.music.desc = !app.music.desc;
                    } else {
                        app.music.sort = s;
                        app.music.desc = false;
                    }
                }
            }
        });
        if app.music.search.len() + (app.music.filter != Filter::All) as usize > 0 && ui.button("Reset view").clicked() {
            app.music.search.clear();
            app.music.filter = Filter::All;
            app.music.sort = Sort::Title;
            app.music.desc = false;
        }
        if !app.music.selected.is_empty() {
            ui.separator();
            ui.label(format!("{} selected", app.music.selected.len()));
        }
    });
}

fn selection(app: &App, list: &[Track], clicked: &Track) -> Vec<Track> {
    if app.music.selected.contains(&clicked.id) && app.music.selected.len() > 1 {
        list.iter().filter(|t| app.music.selected.contains(&t.id)).cloned().collect()
    } else {
        vec![clicked.clone()]
    }
}

/// The songs table (virtualised). `playlist` = item ids for playlist rows.
fn table(app: &mut App, ui: &mut egui::Ui, list: &[Track], playlist: Option<&[i64]>, acts: &mut Vec<Act>) {
    if list.is_empty() {
        crate::ui::empty(ui, "Nothing here", "Try another search or filter.");
        return;
    }
    let playing = app.player.current().map(|s| s.key.clone()).unwrap_or_default();
    // Keyboard: Esc clears, Ctrl+A selects all.
    let (esc, all, del) = ui.input(|i| (i.key_pressed(egui::Key::Escape), i.modifiers.command && i.key_pressed(egui::Key::A), i.key_pressed(egui::Key::Delete)));
    if !ui.ctx().egui_wants_keyboard_input() {
        if esc {
            app.music.selected.clear();
        }
        if all {
            app.music.selected = list.iter().map(|t| t.id).collect();
        }
        if del && !app.music.selected.is_empty() {
            acts.push(Act::Delete(list.iter().filter(|t| app.music.selected.contains(&t.id)).cloned().collect()));
        }
    }
    let playlists = app.db.playlists();
    TableBuilder::new(ui)
        .striped(true)
        .resizable(true)
        .sense(egui::Sense::click())
        .cell_layout(egui::Layout::left_to_right(egui::Align::Center))
        .column(Column::exact(34.0))
        .column(Column::remainder().at_least(200.0).clip(true))
        .column(Column::initial(180.0).clip(true))
        .column(Column::initial(180.0).clip(true))
        .column(Column::exact(60.0))
        .column(Column::exact(50.0))
        .header(22.0, |mut h| {
            for t in ["", "Title", "Artist", "Album", "Length", "Plays"] {
                h.col(|ui| {
                    ui.strong(t);
                });
            }
        })
        .body(|body| {
            body.rows(40.0, list.len(), |mut row| {
                let i = row.index();
                let t = &list[i];
                let is_playing = playing == format!("track:{}", t.path);
                row.set_selected(app.music.selected.contains(&t.id));
                row.col(|ui| crate::ui::art(ui, t.cover.as_deref(), 32.0));
                row.col(|ui| {
                    let txt = RichText::new(t.display_title());
                    ui.label(if is_playing { txt.color(crate::ui::accent(ui)).strong() } else { txt });
                });
                row.col(|ui| {
                    ui.label(t.display_artist());
                });
                row.col(|ui| {
                    ui.label(RichText::new(t.display_album()).weak());
                });
                row.col(|ui| {
                    ui.label(t.duration_ms.map(|d| fmt_time(d as f64 / 1000.0)).unwrap_or_default());
                });
                row.col(|ui| {
                    ui.label(RichText::new(t.play_count.to_string()).weak());
                });
                let r = row.response();
                if r.clicked() {
                    let m = r.ctx.input(|i| i.modifiers);
                    if m.command {
                        if !app.music.selected.remove(&t.id) {
                            app.music.selected.insert(t.id);
                        }
                        app.music.anchor = Some(i);
                    } else if m.shift {
                        let a = app.music.anchor.unwrap_or(i);
                        for j in a.min(i)..=a.max(i) {
                            app.music.selected.insert(list[j].id);
                        }
                    } else {
                        app.music.selected.clear();
                        app.music.selected.insert(t.id);
                        app.music.anchor = Some(i);
                    }
                }
                if r.double_clicked() {
                    acts.push(Act::Play(list.to_vec(), i));
                }
                r.context_menu(|ui| {
                    let sel = selection(app, list, t);
                    let n = sel.len();
                    if n > 1 {
                        ui.label(RichText::new(format!("{n} songs")).weak());
                    }
                    if ui.button("▶ Play").clicked() {
                        if n > 1 {
                            acts.push(Act::Play(sel.clone(), 0));
                        } else {
                            acts.push(Act::Play(list.to_vec(), i));
                        }
                        ui.close();
                    }
                    if ui.button("Play next").clicked() {
                        acts.push(Act::PlayNext(sel.clone()));
                        ui.close();
                    }
                    if ui.button("Add to queue").clicked() {
                        acts.push(Act::Enqueue(sel.clone()));
                        ui.close();
                    }
                    ui.menu_button("Add to playlist", |ui| {
                        for p in &playlists {
                            if ui.button(&p.name).clicked() {
                                acts.push(Act::AddToPlaylist(p.id, sel.iter().map(|t| t.id).collect()));
                                ui.close();
                            }
                        }
                        ui.separator();
                        if ui.button("New playlist…").clicked() {
                            acts.push(Act::NewPlaylist(sel.iter().map(|t| t.id).collect()));
                            ui.close();
                        }
                    });
                    if let Some(items) = playlist {
                        ui.separator();
                        if ui.button("Move up").clicked() {
                            acts.push(Act::MoveItem(i, -1));
                            ui.close();
                        }
                        if ui.button("Move down").clicked() {
                            acts.push(Act::MoveItem(i, 1));
                            ui.close();
                        }
                        if ui.button("Remove from playlist").clicked() {
                            acts.push(Act::RemoveItem(items[i]));
                            ui.close();
                        }
                    }
                    ui.separator();
                    if n == 1 && ui.button("Details").clicked() {
                        acts.push(Act::Details(t.clone()));
                        ui.close();
                    }
                    if ui.button("Show in folder").clicked() {
                        acts.push(Act::Reveal(t.path.clone()));
                        ui.close();
                    }
                    if ui.button(RichText::new("Delete from disk").color(egui::Color32::from_rgb(230, 100, 90))).clicked() {
                        acts.push(Act::Delete(sel.clone()));
                        ui.close();
                    }
                });
            });
        });
}

fn group_key(view: View, t: &Track) -> String {
    match view {
        View::Albums => format!("{} — {}", t.display_album(), t.display_artist()),
        View::Artists => t.display_artist(),
        _ => Path::new(&t.path).parent().map(|p| p.to_string_lossy().to_string()).unwrap_or_default(),
    }
}

fn groups(app: &mut App, ui: &mut egui::Ui, acts: &mut Vec<Act>) {
    let view = app.music.view;
    if let Some(g) = app.music.open_group.clone() {
        let mut list: Vec<Track> = app.tracks.iter().filter(|t| group_key(view, t) == g).cloned().collect();
        list.sort_by(|a, b| a.track_no.cmp(&b.track_no).then(a.display_title().cmp(&b.display_title())));
        ui.horizontal(|ui| {
            if ui.button("← Back").clicked() {
                app.music.open_group = None;
            }
            ui.heading(&g);
            ui.label(RichText::new(format!("{} songs", list.len())).weak());
            if ui.button("▶ Play").clicked() {
                acts.push(Act::Play(list.clone(), 0));
            }
            if ui.button("🔀 Shuffle").clicked() {
                use rand::seq::SliceRandom;
                let mut l = list.clone();
                l.shuffle(&mut rand::rng());
                acts.push(Act::Play(l, 0));
            }
        });
        table(app, ui, &list, None, acts);
        return;
    }
    let mut map: BTreeMap<String, (usize, Option<String>)> = BTreeMap::new();
    for t in &app.tracks {
        let e = map.entry(group_key(view, t)).or_insert((0, None));
        e.0 += 1;
        if e.1.is_none() {
            e.1 = t.cover.clone();
        }
    }
    ui.horizontal(|ui| {
        crate::ui::search_box(ui, &mut app.music.search, "Filter");
    });
    let q = app.music.search.to_lowercase();
    let items: Vec<_> = map.into_iter().filter(|(k, _)| q.is_empty() || k.to_lowercase().contains(&q)).collect();
    egui::ScrollArea::vertical().show_rows(ui, 52.0, items.len(), |ui, range| {
        for (k, (n, cover)) in &items[range] {
            let r = ui
                .horizontal(|ui| {
                    crate::ui::art(ui, cover.as_deref(), 44.0);
                    ui.vertical(|ui| {
                        ui.label(RichText::new(k).strong());
                        ui.label(RichText::new(format!("{n} songs")).weak());
                    });
                    ui.allocate_space(egui::vec2(ui.available_width(), 1.0));
                })
                .response
                .interact(egui::Sense::click());
            if r.clicked() {
                app.music.open_group = Some(k.clone());
                app.music.search.clear();
            }
            r.context_menu(|ui| {
                let list: Vec<Track> = app.tracks.iter().filter(|t| &group_key(view, t) == k).cloned().collect();
                if ui.button("Play").clicked() {
                    acts.push(Act::Play(list.clone(), 0));
                    ui.close();
                }
                if ui.button("Add to queue").clicked() {
                    acts.push(Act::Enqueue(list));
                    ui.close();
                }
            });
        }
    });
}

fn playlists(app: &mut App, ui: &mut egui::Ui, acts: &mut Vec<Act>) {
    if let Some(id) = app.music.open_playlist {
        let items = app.db.playlist_tracks(id);
        let name = app.db.playlists().into_iter().find(|p| p.id == id).map(|p| p.name).unwrap_or_default();
        let list: Vec<Track> = items.iter().map(|(_, t)| t.clone()).collect();
        let ids: Vec<i64> = items.iter().map(|(i, _)| *i).collect();
        ui.horizontal(|ui| {
            if ui.button("← Back").clicked() {
                app.music.open_playlist = None;
            }
            ui.heading(&name);
            ui.label(RichText::new(format!("{} songs", list.len())).weak());
            if ui.button("▶ Play").clicked() {
                acts.push(Act::Play(list.clone(), 0));
            }
            if ui.button("Copy track list").clicked() {
                let text: Vec<String> = list.iter().map(|t| format!("{} - {}", t.display_artist(), t.display_title())).collect();
                ui.ctx().copy_text(format!("{name}\n{}", text.join("\n")));
            }
        });
        table(app, ui, &list, Some(&ids), acts);
        return;
    }
    ui.horizontal(|ui| {
        ui.add(egui::TextEdit::singleline(&mut app.music.new_playlist).hint_text("New playlist name"));
        if ui.button("Create").clicked() && !app.music.new_playlist.trim().is_empty() {
            app.db.create_playlist(app.music.new_playlist.trim());
            app.music.new_playlist.clear();
        }
    });
    ui.separator();
    let pls = app.db.playlists();
    if pls.is_empty() {
        crate::ui::empty(ui, "No playlists", "Create one above, or right-click songs → Add to playlist.");
    }
    let mut delete = None;
    for p in pls {
        ui.horizontal(|ui| {
            if let Some((rid, name)) = &mut app.music.rename {
                if *rid == p.id {
                    let r = ui.text_edit_singleline(name);
                    if ui.button("Save").clicked() || (r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter))) {
                        if !app.db.rename_playlist(p.id, name.trim()) {
                            app.toast("A playlist with that name exists");
                        }
                        app.music.rename = None;
                    }
                    return;
                }
            }
            if ui.add(egui::Button::new(RichText::new(&p.name).strong()).frame(false)).clicked() {
                app.music.open_playlist = Some(p.id);
            }
            ui.label(RichText::new(format!("{} songs", p.count)).weak());
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if ui.button("🗑").on_hover_text("Delete playlist").clicked() {
                    delete = Some(p.id);
                }
                if ui.button("✏").on_hover_text("Rename").clicked() {
                    app.music.rename = Some((p.id, p.name.clone()));
                }
                if ui.button("▶").clicked() {
                    acts.push(Act::Play(app.db.playlist_tracks(p.id).into_iter().map(|(_, t)| t).collect(), 0));
                }
            });
        });
    }
    if let Some(id) = delete {
        app.db.delete_playlist(id);
    }
}

pub fn apply(app: &mut App, acts: Vec<Act>) {
    for a in acts {
        match a {
            Act::Play(list, i) => app.play(list.iter().map(track_source).collect(), i),
            Act::PlayNext(list) => app.play_next(list.iter().map(track_source).collect()),
            Act::Enqueue(list) => app.enqueue(list.iter().map(track_source).collect()),
            Act::AddToPlaylist(p, ids) => {
                app.db.add_to_playlist(p, &ids);
                app.toast(format!("Added {} to the playlist", ids.len()));
            }
            Act::NewPlaylist(ids) => app.music.pending_playlist_tracks = Some(ids),
            Act::Details(t) => app.music.details = Some(t),
            Act::Reveal(p) => crate::ui::reveal(Path::new(&p)),
            Act::RemoveItem(id) => app.db.remove_playlist_item(id),
            Act::MoveItem(i, d) => {
                if let Some(pid) = app.music.open_playlist {
                    let mut ids: Vec<i64> = app.db.playlist_tracks(pid).iter().map(|(i, _)| *i).collect();
                    let j = i as i32 + d;
                    if j >= 0 && (j as usize) < ids.len() {
                        ids.swap(i, j as usize);
                        app.db.reorder_playlist(&ids);
                    }
                }
            }
            Act::Delete(list) => delete_tracks(app, list.iter().map(|t| PathBuf::from(&t.path)).collect()),
        }
    }
}

/// Deletes files with a 6-second Undo; library, podcasts and queue follow.
pub fn delete_tracks(app: &mut App, paths: Vec<PathBuf>) {
    match crate::files::stash(&paths) {
        Ok(stashed) => {
            let strs: Vec<String> = paths.iter().map(|p| p.to_string_lossy().to_string()).collect();
            app.db.delete_tracks(&strs);
            let keys: HashSet<String> = strs.iter().map(|s| format!("track:{s}")).chain(strs.iter().map(|s| format!("file:{s}"))).collect();
            let mut i = 0;
            while i < app.player.queue.len() {
                if keys.contains(&app.player.queue[i].key) {
                    app.player.remove_from_queue(&app.db, i);
                } else {
                    i += 1;
                }
            }
            app.music.selected.clear();
            let n = stashed.len();
            let s2 = stashed.clone();
            app.toast_undo(
                format!("Deleted {n} file{}", if n == 1 { "" } else { "s" }),
                move |app| {
                    crate::files::restore(&stashed);
                    let back: Vec<PathBuf> = stashed.iter().map(|(o, _)| o.clone()).collect();
                    crate::scanner::index_files(&app.db, &back);
                    app.files.dirty = true;
                },
                move |_| crate::files::purge(&s2),
            );
            app.files.dirty = true;
        }
        Err(e) => app.toast(e),
    }
}

fn find_dups(app: &mut App) {
    app.music.dups_loading = true;
    app.music.dups = Some(vec![]);
    let tracks = app.tracks.clone();
    app.bg(
        move || crate::scanner::find_duplicates(&tracks),
        |app, groups| {
            app.music.dups_loading = false;
            app.music.dup_selected = groups.iter().flat_map(|g| g.tracks.iter().skip(1).map(|t| t.path.clone())).collect();
            app.music.dups = Some(groups);
        },
    );
}

pub fn windows(app: &mut App, ctx: &egui::Context) {
    if let Some(ids) = app.music.pending_playlist_tracks.clone() {
        let mut open = true;
        egui::Window::new("New playlist").open(&mut open).collapsible(false).show(ctx, |ui| {
            ui.text_edit_singleline(&mut app.music.new_playlist);
            if ui.button("Create and add").clicked() && !app.music.new_playlist.trim().is_empty() {
                if let Some(p) = app.db.create_playlist(app.music.new_playlist.trim()) {
                    app.db.add_to_playlist(p, &ids);
                }
                app.music.new_playlist.clear();
                app.music.pending_playlist_tracks = None;
            }
        });
        if !open {
            app.music.pending_playlist_tracks = None;
        }
    }
    if let Some(t) = app.music.details.clone() {
        let mut open = true;
        egui::Window::new("Song details").open(&mut open).show(ctx, |ui| {
            ui.horizontal(|ui| {
                crate::ui::art(ui, t.cover.as_deref(), 120.0);
                egui::Grid::new("details").num_columns(2).show(ui, |ui| {
                    for (k, v) in [
                        ("Title", t.display_title()),
                        ("Artist", t.display_artist()),
                        ("Album", t.display_album()),
                        ("Genre", t.genre.clone().unwrap_or_default()),
                        ("Track", t.track_no.map(|n| n.to_string()).unwrap_or_default()),
                        ("Year", t.year.map(|n| n.to_string()).unwrap_or_default()),
                        ("Length", t.duration_ms.map(|d| fmt_time(d as f64 / 1000.0)).unwrap_or_default()),
                        ("Size", crate::config::human_bytes(t.size as u64)),
                        ("Plays", t.play_count.to_string()),
                        ("File", t.path.clone()),
                    ] {
                        ui.label(RichText::new(k).weak());
                        ui.label(v);
                        ui.end_row();
                    }
                });
            });
        });
        if !open {
            app.music.details = None;
        }
    }
    if app.music.dups.is_some() {
        let mut open = true;
        let mut delete: Option<Vec<PathBuf>> = None;
        egui::Window::new("Duplicates").open(&mut open).default_size([640.0, 480.0]).show(ctx, |ui| {
            if app.music.dups_loading {
                ui.horizontal(|ui| {
                    ui.spinner();
                    ui.label("Comparing files…");
                });
                return;
            }
            let groups = app.music.dups.clone().unwrap_or_default();
            if groups.is_empty() {
                ui.label("No duplicates found.");
                return;
            }
            ui.label(format!("{} groups. The first copy in each is the one we suggest keeping.", groups.len()));
            egui::ScrollArea::vertical().max_height(380.0).show(ui, |ui| {
                for g in &groups {
                    ui.separator();
                    ui.label(RichText::new(&g.reason).weak());
                    for t in &g.tracks {
                        let mut on = app.music.dup_selected.contains(&t.path);
                        if ui.checkbox(&mut on, format!("{} · {} · {}", t.display_title(), crate::config::human_bytes(t.size as u64), t.path)).changed() {
                            if on {
                                app.music.dup_selected.insert(t.path.clone());
                            } else {
                                app.music.dup_selected.remove(&t.path);
                            }
                        }
                    }
                }
            });
            ui.separator();
            if ui.button(format!("Delete {} selected", app.music.dup_selected.len())).clicked() {
                delete = Some(app.music.dup_selected.iter().map(PathBuf::from).collect());
            }
        });
        if let Some(d) = delete {
            delete_tracks(app, d);
            app.music.dups = None;
        }
        if !open {
            app.music.dups = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn view_sorts_and_filters() {
        let a = Track { id: 1, path: "/m/YouTube/b.m4a".into(), title: Some("B".into()), play_count: 3, ..Default::default() };
        let b = Track { id: 2, path: "/m/a.mp3".into(), title: Some("a".into()), ..Default::default() };
        let v = apply_view(&[a.clone(), b.clone()], "", Filter::All, Sort::Title, false);
        assert_eq!(v[0].id, 2);
        let v = apply_view(&[a.clone(), b.clone()], "", Filter::YouTube, Sort::Title, false);
        assert_eq!(v.len(), 1);
        let v = apply_view(&[a, b], "", Filter::NeverPlayed, Sort::Plays, false);
        assert_eq!(v[0].id, 2);
    }
}
