//! Radio: My radio (favorites + your own streams), Browse (Radio Browser
//! with filters), Radiko (stations, on air now, schedule, time-free, DVR).

use egui::RichText;
use std::collections::HashMap;
use std::time::{Duration, Instant};

use crate::app::{App, radiko_source, station_source, timefree_source};
use crate::config::DvrTimer;
use crate::db::Station;
use crate::radio::{self, Facet, Program, RadikoStation, SearchQuery};

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum Sub {
    Mine,
    #[default]
    Browse,
    Radiko,
    Recordings,
}

#[derive(Default)]
pub struct CustomEdit {
    id: Option<i64>,
    name: String,
    url: String,
    homepage: String,
    favicon: String,
    testing: bool,
    result: Option<Result<String, String>>,
}

pub struct TimerEdit {
    station: Station,
    date: String,
    start: String,
    minutes: u32,
}

#[derive(Default)]
pub struct RadioUi {
    pub sub: Sub,
    query: SearchQuery,
    search: String,
    results: Option<Result<Vec<Station>, String>>,
    loading: bool,
    searched: Option<SearchQuery>,
    facets: HashMap<String, Vec<Facet>>,
    facet_loading: bool,
    facet_filter: String,
    radiko_state: Option<Result<(), String>>,
    radiko_loading: bool,
    pub radiko_stations: Vec<RadikoStation>,
    pub area: String,
    pub now: HashMap<String, Program>,
    last_now: Option<Instant>,
    schedule: Option<(RadikoStation, Option<Result<Vec<Program>, String>>)>,
    custom: Option<CustomEdit>,
    timer: Option<TimerEdit>,
    info: Option<Station>,
}

pub fn slot(p: &Program) -> String {
    let f = |ms: i64| chrono::DateTime::from_timestamp_millis(ms).map(|d| d.with_timezone(&chrono::Local).format("%a %H:%M").to_string()).unwrap_or_default();
    let e = chrono::DateTime::from_timestamp_millis(p.ends_at).map(|d| d.with_timezone(&chrono::Local).format("%H:%M").to_string()).unwrap_or_default();
    format!("{}–{e}", f(p.starts_at))
}

pub fn program_card(ui: &mut egui::Ui, p: &Program) {
    ui.horizontal(|ui| {
        if !p.image.is_empty() {
            crate::ui::art(ui, Some(&p.image), 64.0);
        }
        ui.vertical(|ui| {
            ui.label(RichText::new("ON AIR").small().color(crate::ui::accent(ui)));
            ui.label(RichText::new(&p.title).strong());
            if !p.performer.is_empty() {
                ui.label(&p.performer);
            }
            ui.label(RichText::new(slot(p)).weak());
            let now = crate::config::now_ms();
            if p.ends_at > p.starts_at && now >= p.starts_at {
                let frac = ((now - p.starts_at) as f32 / (p.ends_at - p.starts_at) as f32).clamp(0.0, 1.0);
                ui.add(egui::ProgressBar::new(frac).desired_width(200.0).text(format!("{} min left", ((p.ends_at - now).max(0) / 60000))));
            }
        });
    });
    if !p.description.is_empty() {
        ui.label(RichText::new(crate::podcasts::plain(&p.description)).small());
    }
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.heading("Radio");
        ui.add_space(12.0);
        for (s, l) in [(Sub::Mine, "My radio"), (Sub::Browse, "Browse"), (Sub::Radiko, "Radiko"), (Sub::Recordings, "⏺ Recordings")] {
            if ui.selectable_label(app.radio.sub == s, l).clicked() {
                app.radio.sub = s;
            }
        }
    });
    ui.separator();
    match app.radio.sub {
        Sub::Mine => mine(app, ui),
        Sub::Browse => browse(app, ui),
        Sub::Radiko => radiko(app, ui),
        Sub::Recordings => crate::ui::recordings::list(app, ui),
    }
}

/// Plays `list` (all as one queue, like a dial).
fn play_stations(app: &mut App, list: &[Station], i: usize) {
    let mut sources = vec![];
    for s in list {
        let mut s = s.clone();
        if s.id == 0 {
            s.id = app.db.upsert_station(&s);
        }
        sources.push(station_source(&s));
    }
    app.play(sources, i);
}

fn station_row(app: &mut App, ui: &mut egui::Ui, s: &Station, list: &[Station], i: usize) {
    let fav = app.db.station(&s.source, &s.uuid).map(|x| x.favorite).unwrap_or(false);
    let playing = app.player.current().map(|c| c.title == s.name && c.live).unwrap_or(false);
    let r = crate::ui::click_row(ui, |ui| {
            crate::ui::art(ui, Some(&s.favicon), 40.0);
            ui.vertical(|ui| {
                let t = RichText::new(&s.name).strong();
                ui.label(if playing { t.color(crate::ui::accent(ui)) } else { t });
                let detail: Vec<String> = [s.country.clone(), s.codec.clone(), if s.bitrate > 0 { format!("{} kbps", s.bitrate) } else { String::new() }, s.tags.split(',').take(3).collect::<Vec<_>>().join(", ")]
                    .into_iter()
                    .filter(|x| !x.is_empty())
                    .collect();
                ui.label(RichText::new(detail.join(" · ")).small().weak());
            });
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                if ui.button(if fav { "★" } else { "☆" }).on_hover_text("Favorite").clicked() {
                    let id = if s.id > 0 { s.id } else { app.db.upsert_station(s) };
                    app.db.set_favorite(id, !fav);
                }
            });
        });
    if r.clicked() {
        play_stations(app, list, i);
    }
    r.context_menu(|ui| {
        if ui.button("Play").clicked() {
            play_stations(app, list, i);
            ui.close();
        }
        if ui.button("Station info").clicked() {
            app.radio.info = Some(s.clone());
            ui.close();
        }
        if ui.button("Copy link").clicked() {
            ui.ctx().copy_text(if s.homepage.is_empty() { s.stream_url.clone() } else { s.homepage.clone() });
            ui.close();
        }
        if ui.button("Schedule a recording…").clicked() {
            let mut st = s.clone();
            if st.id == 0 {
                st.id = app.db.upsert_station(&st);
            }
            let now = chrono::Local::now() + chrono::Duration::minutes(5);
            app.radio.timer = Some(TimerEdit { station: st, date: now.format("%Y-%m-%d").to_string(), start: now.format("%H:%M").to_string(), minutes: 60 });
            ui.close();
        }
        if s.source == "custom" {
            ui.separator();
            if ui.button("Edit").clicked() {
                app.radio.custom = Some(CustomEdit { id: Some(s.id), name: s.name.clone(), url: s.stream_url.clone(), homepage: s.homepage.clone(), favicon: s.favicon.clone(), ..Default::default() });
                ui.close();
            }
            if ui.button("Delete").clicked() {
                app.db.delete_station(s.id);
                ui.close();
            }
        }
    });
}

fn mine(app: &mut App, ui: &mut egui::Ui) {
    let favs = app.db.favorites();
    let custom = app.db.custom_stations();
    egui::ScrollArea::vertical().show(ui, |ui| {
        ui.horizontal(|ui| {
            ui.label(RichText::new("Favorites").strong());
            ui.label(RichText::new(format!("{}", favs.len())).weak());
        });
        if favs.is_empty() {
            ui.label(RichText::new("Star stations in Browse or Radiko to keep them here.").weak());
        }
        for (i, s) in favs.iter().enumerate() {
            if s.source == "radiko" {
                // Radiko favorites play through the proxy.
                let rs = RadikoStation { id: s.uuid.clone(), name: s.name.clone(), logo: s.favicon.clone(), area_id: s.country.clone(), ..Default::default() };
                ui.horizontal(|ui| {
                    crate::ui::art(ui, Some(&s.favicon), 40.0);
                    ui.label(RichText::new(&s.name).strong());
                    ui.label(RichText::new("Radiko").small().weak());
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.button("★").clicked() {
                            app.db.set_favorite(s.id, false);
                        }
                        if ui.button("▶").clicked() {
                            let src = radiko_source(&rs, app.radio.now.get(&rs.id));
                            app.play(vec![src], 0);
                        }
                    });
                });
            } else {
                station_row(app, ui, s, &favs, i);
            }
        }
        ui.add_space(12.0);
        ui.horizontal(|ui| {
            ui.label(RichText::new("My stations").strong());
            if ui.button("+ Add a stream").clicked() {
                app.radio.custom = Some(CustomEdit::default());
            }
        });
        if custom.is_empty() {
            ui.label(RichText::new("Add any internet radio stream (.mp3, .aac, .m3u, .pls, .m3u8).").weak());
        }
        for (i, s) in custom.iter().enumerate() {
            station_row(app, ui, s, &custom, i);
        }
    });
}

fn run_search(app: &mut App) {
    let mut q = app.radio.query.clone();
    q.name = app.radio.search.trim().to_string();
    app.radio.loading = true;
    app.radio.searched = Some(q.clone());
    app.bg(
        move || radio::search(&q),
        |app, r| {
            app.radio.loading = false;
            app.radio.results = Some(r);
        },
    );
}

fn load_facets(app: &mut App) {
    if app.radio.facet_loading || !app.radio.facets.is_empty() {
        return;
    }
    app.radio.facet_loading = true;
    app.bg(
        || {
            let mut m = HashMap::new();
            for k in ["countries", "languages", "tags", "codecs"] {
                if let Ok(v) = radio::facets(k) {
                    m.insert(k.to_string(), v);
                }
            }
            m
        },
        |app, m| {
            app.radio.facet_loading = false;
            app.radio.facets = m;
        },
    );
}

fn facet_combo(ui: &mut egui::Ui, id: &str, label: &str, value: &mut String, list: &[Facet], use_code: bool, filter: &mut String) -> bool {
    let mut changed = false;
    let shown = if value.is_empty() { format!("{label}: any") } else { format!("{label}: {value}") };
    egui::ComboBox::from_id_salt(id).selected_text(shown).height(400.0).show_ui(ui, |ui| {
        ui.text_edit_singleline(filter);
        if ui.selectable_label(value.is_empty(), "Any").clicked() {
            value.clear();
            changed = true;
        }
        let f = filter.to_lowercase();
        for x in list.iter().filter(|x| f.is_empty() || x.name.to_lowercase().contains(&f)).take(300) {
            let v = if use_code { x.code.clone() } else { x.name.clone() };
            if ui.selectable_label(*value == v, format!("{} ({})", x.name, x.count)).clicked() {
                *value = v;
                changed = true;
            }
        }
    });
    changed
}

fn browse(app: &mut App, ui: &mut egui::Ui) {
    load_facets(app);
    if app.radio.results.is_none() && !app.radio.loading {
        app.radio.query = SearchQuery::popular();
        run_search(app);
    }
    let mut go = false;
    ui.horizontal_wrapped(|ui| {
        let r = crate::ui::search_box(ui, &mut app.radio.search, "Search stations");
        if r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter)) {
            go = true;
        }
        if ui.button("Search").clicked() {
            go = true;
        }
        let f = app.radio.facets.clone();
        let mut filt = std::mem::take(&mut app.radio.facet_filter);
        go |= facet_combo(ui, "cc", "Country", &mut app.radio.query.country_code, f.get("countries").map(|v| v.as_slice()).unwrap_or(&[]), true, &mut filt);
        go |= facet_combo(ui, "lang", "Language", &mut app.radio.query.language, f.get("languages").map(|v| v.as_slice()).unwrap_or(&[]), false, &mut filt);
        go |= facet_combo(ui, "tag", "Genre", &mut app.radio.query.tag, f.get("tags").map(|v| v.as_slice()).unwrap_or(&[]), false, &mut filt);
        go |= facet_combo(ui, "codec", "Format", &mut app.radio.query.codec, f.get("codecs").map(|v| v.as_slice()).unwrap_or(&[]), false, &mut filt);
        app.radio.facet_filter = filt;
        egui::ComboBox::from_id_salt("bitrate").selected_text(if app.radio.query.bitrate_min > 0 { format!("≥ {} kbps", app.radio.query.bitrate_min) } else { "Any bitrate".into() }).show_ui(ui, |ui| {
            for b in [0u32, 64, 96, 128, 192, 256, 320] {
                if ui.selectable_label(app.radio.query.bitrate_min == b, if b == 0 { "Any".into() } else { format!("≥ {b} kbps") }).clicked() {
                    app.radio.query.bitrate_min = b;
                    go = true;
                }
            }
        });
        let orders = [("clickcount", "Most listened"), ("votes", "Top voted"), ("clicktrend", "Trending"), ("bitrate", "Quality"), ("name", "Name"), ("changetimestamp", "Recently updated"), ("random", "Random")];
        let cur = orders.iter().find(|o| o.0 == app.radio.query.order).map(|o| o.1).unwrap_or("Most listened");
        egui::ComboBox::from_id_salt("order").selected_text(format!("Sort: {cur}")).show_ui(ui, |ui| {
            for (k, l) in orders {
                if ui.selectable_label(app.radio.query.order == k, l).clicked() {
                    app.radio.query.order = k.into();
                    app.radio.query.reverse = k != "name";
                    go = true;
                }
            }
        });
    });
    // Popular genres as quick chips.
    if let Some(tags) = app.radio.facets.get("tags").cloned() {
        ui.horizontal_wrapped(|ui| {
            for t in tags.iter().take(14) {
                if ui.selectable_label(app.radio.query.tag == t.name, &t.name).clicked() {
                    app.radio.query.tag = if app.radio.query.tag == t.name { String::new() } else { t.name.clone() };
                    go = true;
                }
            }
        });
    }
    if go {
        run_search(app);
    }
    ui.separator();
    if app.radio.loading {
        ui.spinner();
        return;
    }
    match app.radio.results.clone() {
        Some(Ok(list)) if list.is_empty() => crate::ui::empty(ui, "No stations", "Try fewer filters."),
        Some(Ok(list)) => {
            egui::ScrollArea::vertical().show_rows(ui, 48.0, list.len(), |ui, range| {
                for i in range {
                    station_row(app, ui, &list[i], &list, i);
                }
            });
        }
        Some(Err(e)) => {
            if crate::ui::error(ui, &e) {
                run_search(app);
            }
        }
        None => {}
    }
}

fn load_radiko(app: &mut App) {
    if app.radio.radiko_loading {
        return;
    }
    app.radio.radiko_loading = true;
    let r = app.radiko();
    let area = app.settings.radiko_area.clone();
    app.bg(
        move || -> Result<(String, Vec<RadikoStation>, HashMap<String, Program>), String> {
            r.health()?;
            let (area, st) = r.stations(&area)?;
            let now = r.now(&area).unwrap_or_default();
            Ok((area, st, now))
        },
        |app, res| {
            app.radio.radiko_loading = false;
            match res {
                Ok((area, st, now)) => {
                    app.radio.area = area;
                    app.radio.radiko_stations = st;
                    app.radio.now = now;
                    app.radio.last_now = Some(Instant::now());
                    app.radio.radiko_state = Some(Ok(()));
                }
                Err(e) => app.radio.radiko_state = Some(Err(e)),
            }
        },
    );
}

fn refresh_now(app: &mut App) {
    let due = app.radio.last_now.map(|t| t.elapsed() > Duration::from_secs(60)).unwrap_or(false);
    let ended = app.radio.now.values().any(|p| p.ends_at > 0 && p.ends_at < crate::config::now_ms());
    if (due || ended) && !app.radio.radiko_loading {
        app.radio.last_now = Some(Instant::now());
        let (r, area) = (app.radiko(), app.radio.area.clone());
        app.bg(move || r.now(&area), |app, res| {
            if let Ok(n) = res {
                app.radio.now = n;
            }
        });
    }
}

fn radiko(app: &mut App, ui: &mut egui::Ui) {
    if app.radio.radiko_state.is_none() {
        load_radiko(app);
    }
    refresh_now(app);
    ui.horizontal(|ui| {
        ui.label(RichText::new(format!("Area: {}", if app.radio.area.is_empty() { "auto" } else { &app.radio.area })).weak());
        egui::ComboBox::from_id_salt("area").selected_text("Change area").show_ui(ui, |ui| {
            if ui.selectable_label(app.settings.radiko_area.is_empty(), "Server's area").clicked() {
                app.settings.radiko_area.clear();
                app.radio.radiko_state = None;
                app.save_settings();
            }
            for i in 1..=47 {
                let a = format!("JP{i}");
                if ui.selectable_label(app.settings.radiko_area == a, &a).clicked() {
                    app.settings.radiko_area = a;
                    app.radio.radiko_state = None;
                    app.save_settings();
                }
            }
        });
        if ui.button("⟳").clicked() {
            app.radio.radiko_state = None;
        }
    });
    ui.separator();
    if app.radio.radiko_loading && app.radio.radiko_stations.is_empty() {
        ui.spinner();
        return;
    }
    if let Some(Err(e)) = app.radio.radiko_state.clone() {
        if crate::ui::error(ui, &e) {
            app.radio.radiko_state = None;
        }
        return;
    }
    let list = app.radio.radiko_stations.clone();
    let sources: Vec<_> = list.iter().map(|s| radiko_source(s, app.radio.now.get(&s.id))).collect();
    egui::ScrollArea::vertical().show(ui, |ui| {
        for (i, s) in list.iter().enumerate() {
            let now = app.radio.now.get(&s.id).cloned();
            let fav = app.db.station("radiko", &s.id).map(|x| x.favorite).unwrap_or(false);
            let playing = app.player.current().map(|c| c.key == format!("radiko:{}", s.id)).unwrap_or(false);
            let r = crate::ui::click_row(ui, |ui| {
                    crate::ui::art(ui, Some(&s.logo), 44.0);
                    ui.vertical(|ui| {
                        let t = RichText::new(&s.name).strong();
                        ui.label(if playing { t.color(crate::ui::accent(ui)) } else { t });
                        if let Some(p) = &now {
                            ui.label(RichText::new(format!("{} · {}", p.title, slot(p))).small());
                        }
                    });
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.button(if fav { "★" } else { "☆" }).clicked() {
                            let id = app.db.upsert_station(&Station {
                                source: "radiko".into(),
                                uuid: s.id.clone(),
                                name: s.name.clone(),
                                favicon: s.logo.clone(),
                                country: s.area_id.clone(),
                                homepage: format!("https://radiko.jp/#!/live/{}", s.id),
                                ..Default::default()
                            });
                            app.db.set_favorite(id, !fav);
                        }
                        if s.timefree && ui.button("Schedule").on_hover_text("Programme guide, time-free replays, recording").clicked() {
                            app.radio.schedule = Some((s.clone(), None));
                        }
                    });
                });
            if r.clicked() {
                app.play(sources.clone(), i);
            }
            r.context_menu(|ui| {
                if ui.button("Copy radiko.jp link").clicked() {
                    ui.ctx().copy_text(format!("https://radiko.jp/#!/live/{}", s.id));
                    ui.close();
                }
            });
        }
    });
}

pub fn windows(app: &mut App, ctx: &egui::Context) {
    schedule_window(app, ctx);
    custom_window(app, ctx);
    timer_window(app, ctx);
    if let Some(s) = app.radio.info.clone() {
        let mut open = true;
        egui::Window::new(&s.name).open(&mut open).show(ctx, |ui| {
            egui::Grid::new("info").num_columns(2).show(ui, |ui| {
                for (k, v) in [("Stream", &s.stream_url), ("Homepage", &s.homepage), ("Country", &s.country), ("Language", &s.language), ("Tags", &s.tags), ("Codec", &s.codec)] {
                    ui.label(RichText::new(k).weak());
                    ui.label(v);
                    ui.end_row();
                }
                ui.label(RichText::new("Bitrate").weak());
                ui.label(format!("{} kbps", s.bitrate));
            });
        });
        if !open {
            app.radio.info = None;
        }
    }
}

fn schedule_window(app: &mut App, ctx: &egui::Context) {
    let Some((st, data)) = app.radio.schedule.clone() else { return };
    if data.is_none() {
        app.radio.schedule = Some((st.clone(), Some(Ok(vec![]))));
        let (r, id) = (app.radiko(), st.id.clone());
        app.bg(move || r.schedule(&id), move |app, res| {
            if let Some((s, _)) = &app.radio.schedule {
                if s.id == st.id {
                    app.radio.schedule = Some((s.clone(), Some(res)));
                }
            }
        });
    }
    let mut open = true;
    let st2 = app.radio.schedule.as_ref().unwrap().0.clone();
    egui::Window::new(format!("{} · schedule", st2.name)).open(&mut open).default_size([560.0, 520.0]).show(ctx, |ui| {
        let Some(Some(res)) = app.radio.schedule.as_ref().map(|s| s.1.clone()) else { return };
        match res {
            Err(e) => {
                ui.label(e);
            }
            Ok(list) if list.is_empty() => {
                ui.spinner();
            }
            Ok(list) => {
                let now = crate::config::now_ms();
                egui::ScrollArea::vertical().show(ui, |ui| {
                    let mut day = String::new();
                    for p in &list {
                        let d = chrono::DateTime::from_timestamp_millis(p.starts_at).map(|d| d.with_timezone(&chrono::Local).format("%A %Y-%m-%d").to_string()).unwrap_or_default();
                        if d != day {
                            day = d.clone();
                            ui.add_space(6.0);
                            ui.label(RichText::new(d).strong().color(crate::ui::accent(ui)));
                        }
                        ui.horizontal(|ui| {
                            let past = p.ends_at <= now;
                            let on = p.starts_at <= now && now < p.ends_at;
                            ui.label(RichText::new(slot(p)).monospace().weak());
                            let t = RichText::new(&p.title);
                            ui.label(if on { t.strong().color(crate::ui::accent(ui)) } else { t }).on_hover_text(format!("{}\n{}", p.performer, crate::podcasts::plain(&p.description)));
                            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                                if past && ui.button("▶ Replay").clicked() {
                                    let src = timefree_source(&st2, p);
                                    app.play(vec![src], 0);
                                }
                                let scheduled = app.settings.dvr_timers.iter().any(|t| t.radiko_id.as_deref() == Some(&st2.id) && t.start_ms == p.starts_at && t.status == "scheduled");
                                let label = if past { "Save this show" } else { "Record this show" };
                                if !scheduled && ui.button(label).clicked() {
                                    add_radiko_timer(app, &st2, p);
                                }
                                if scheduled {
                                    ui.label(RichText::new("⏺ scheduled").small().color(crate::ui::accent(ui)));
                                }
                            });
                        });
                    }
                });
            }
        }
    });
    if !open {
        app.radio.schedule = None;
    }
}

fn add_radiko_timer(app: &mut App, st: &RadikoStation, p: &Program) {
    let id = crate::config::now_ms() as u64;
    app.settings.dvr_timers.push(DvrTimer {
        id,
        station_key: format!("radiko:{}", st.id),
        station_name: st.name.clone(),
        stream_url: String::new(),
        radiko_id: Some(st.id.clone()),
        // Time-free stations are saved from the replay after the show ends.
        timefree: if st.timefree { Some((p.ft.clone(), p.to.clone())) } else { None },
        title: p.title.clone(),
        start_ms: p.starts_at,
        end_ms: p.ends_at,
        status: "scheduled".into(),
        note: String::new(),
    });
    app.save_settings();
    app.toast(if st.timefree { "Will be saved from the replay after it ends" } else { "Recording scheduled" });
}

fn custom_window(app: &mut App, ctx: &egui::Context) {
    let Some(mut c) = app.radio.custom.take() else { return };
    let mut open = true;
    let mut save = false;
    egui::Window::new(if c.id.is_some() { "Edit station" } else { "Add a stream" }).open(&mut open).collapsible(false).show(ctx, |ui| {
        egui::Grid::new("custom").num_columns(2).show(ui, |ui| {
            ui.label("Name");
            ui.text_edit_singleline(&mut c.name);
            ui.end_row();
            ui.label("Stream URL");
            ui.add(egui::TextEdit::singleline(&mut c.url).hint_text("https://…/stream.mp3 or .m3u / .pls / .m3u8").desired_width(360.0));
            ui.end_row();
            ui.label("Homepage");
            ui.text_edit_singleline(&mut c.homepage);
            ui.end_row();
            ui.label("Logo URL");
            ui.text_edit_singleline(&mut c.favicon);
            ui.end_row();
        });
        ui.horizontal(|ui| {
            if ui.add_enabled(!c.testing && !c.url.is_empty(), egui::Button::new("Test")).clicked() {
                c.testing = true;
                c.result = None;
                let url = c.url.trim().to_string();
                app.bg(
                    move || {
                        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
                        crate::audio::source::open(&url, 0.0, stop).map(|o| o.info)
                    },
                    |app, r| {
                        if let Some(c) = app.radio.custom.as_mut() {
                            c.testing = false;
                            c.result = Some(r);
                        }
                    },
                );
            }
            if c.testing {
                ui.spinner();
            }
            match &c.result {
                Some(Ok(info)) => {
                    ui.label(RichText::new(format!("✔ Works: {info}")).color(egui::Color32::from_rgb(110, 190, 110)));
                }
                Some(Err(e)) => {
                    ui.label(RichText::new(format!("✖ {e}")).color(egui::Color32::from_rgb(230, 100, 90)));
                }
                None => {}
            }
        });
        let valid = !c.name.trim().is_empty() && (c.url.starts_with("http://") || c.url.starts_with("https://"));
        if ui.add_enabled(valid, egui::Button::new("Save")).clicked() {
            save = true;
        }
    });
    if save {
        let uuid = c.id.and_then(|id| app.db.custom_stations().into_iter().find(|s| s.id == id).map(|s| s.uuid)).unwrap_or_else(|| format!("custom-{}", crate::config::now_ms()));
        app.db.upsert_station(&Station {
            source: "custom".into(),
            uuid,
            name: c.name.trim().into(),
            stream_url: c.url.trim().into(),
            homepage: c.homepage.trim().into(),
            favicon: c.favicon.trim().into(),
            ..Default::default()
        });
        return;
    }
    if open {
        app.radio.custom = Some(c);
    }
}

fn timer_window(app: &mut App, ctx: &egui::Context) {
    let Some(mut t) = app.radio.timer.take() else { return };
    let mut open = true;
    let mut add = false;
    egui::Window::new(format!("Record {}", t.station.name)).open(&mut open).collapsible(false).show(ctx, |ui| {
        egui::Grid::new("timer").num_columns(2).show(ui, |ui| {
            ui.label("Date (YYYY-MM-DD)");
            ui.text_edit_singleline(&mut t.date);
            ui.end_row();
            ui.label("Start (HH:MM)");
            ui.text_edit_singleline(&mut t.start);
            ui.end_row();
            ui.label("Length (minutes)");
            ui.add(egui::DragValue::new(&mut t.minutes).range(1..=720));
            ui.end_row();
        });
        ui.label(RichText::new("The app must be running at the start time.").weak());
        add = ui.button("Add timer").clicked();
    });
    if add {
        let parsed = chrono::NaiveDateTime::parse_from_str(&format!("{} {}", t.date.trim(), t.start.trim()), "%Y-%m-%d %H:%M")
            .ok()
            .and_then(|n| n.and_local_timezone(chrono::Local).single());
        match parsed {
            Some(start) => {
                let start_ms = start.timestamp_millis();
                app.settings.dvr_timers.push(DvrTimer {
                    id: crate::config::now_ms() as u64,
                    station_key: format!("station:{}", t.station.id),
                    station_name: t.station.name.clone(),
                    stream_url: t.station.stream_url.clone(),
                    radiko_id: None,
                    timefree: None,
                    title: format!("{} {}", t.date, t.start),
                    start_ms,
                    end_ms: start_ms + t.minutes as i64 * 60_000,
                    status: "scheduled".into(),
                    note: String::new(),
                });
                app.save_settings();
                app.toast("Recording scheduled");
                return;
            }
            None => app.toast("Use a date like 2026-12-24 and a time like 18:30"),
        }
    }
    if open {
        app.radio.timer = Some(t);
    }
}
