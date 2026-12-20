//! Podcasts: Following (show pages, episodes, downloads), Discover (charts,
//! categories, search, previews), Downloaded; RSS by URL and OPML.

use egui::RichText;
use std::collections::HashMap;

use crate::app::{App, episode_source};
use crate::audio::player::{Kind, Source};
use crate::config::fmt_time;
use crate::db::{Episode, Podcast};
use crate::podcasts::{self, PreviewEpisode, ShowResult};

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum Sub {
    #[default]
    Following,
    Discover,
    Downloaded,
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub enum EpFilter {
    #[default]
    All,
    Downloaded,
    Unplayed,
}

#[derive(Default)]
pub struct PodcastsUi {
    pub sub: Sub,
    open_show: Option<i64>,
    filter: EpFilter,
    rss_url: String,
    adding: bool,
    refreshing: bool,
    search: String,
    category: Option<String>,
    results: Option<Result<Vec<ShowResult>, String>>,
    results_title: String,
    loading: bool,
    preview: Option<(ShowResult, Option<Result<Vec<PreviewEpisode>, String>>)>,
    notes: Option<Episode>,
    shows_cache: HashMap<i64, Podcast>,
}

fn follow(app: &mut App, feed: String, open: bool) {
    app.podcasts.adding = true;
    let db = app.db.clone();
    app.bg(
        move || podcasts::fetch_feed(&feed).map(|(p, e)| db.save_podcast(&p, &e)),
        move |app, r| {
            app.podcasts.adding = false;
            match r {
                Ok(id) => {
                    app.toast("Following");
                    if open {
                        app.podcasts.sub = Sub::Following;
                        app.podcasts.open_show = Some(id);
                        app.podcasts.preview = None;
                    }
                }
                Err(e) => app.toast(e),
            }
        },
    );
}

fn refresh(app: &mut App, shows: Vec<Podcast>) {
    app.podcasts.refreshing = true;
    let db = app.db.clone();
    app.bg(
        move || {
            let mut errors = 0;
            for p in shows {
                match podcasts::fetch_feed(&p.feed_url) {
                    Ok((np, eps)) => {
                        db.save_podcast(&np, &eps);
                    }
                    Err(_) => errors += 1,
                }
            }
            errors
        },
        |app, errors| {
            app.podcasts.refreshing = false;
            app.toast(if errors == 0 { "Shows refreshed".to_string() } else { format!("Refreshed; {errors} feed(s) failed") });
        },
    );
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    ui.horizontal(|ui| {
        ui.heading("Podcasts");
        ui.add_space(12.0);
        for (s, l) in [(Sub::Following, "Following"), (Sub::Discover, "Discover"), (Sub::Downloaded, "Downloaded")] {
            if ui.selectable_label(app.podcasts.sub == s, l).clicked() {
                app.podcasts.sub = s;
                if s == Sub::Following {
                    app.podcasts.open_show = None;
                }
            }
        }
    });
    ui.separator();
    let shows = app.db.podcasts();
    app.podcasts.shows_cache = shows.iter().map(|s| (s.id, s.clone())).collect();
    match app.podcasts.sub {
        Sub::Following => match app.podcasts.open_show.and_then(|id| shows.iter().find(|s| s.id == id).cloned()) {
            Some(p) => show_page(app, ui, &p),
            None => following(app, ui, &shows),
        },
        Sub::Discover => discover(app, ui),
        Sub::Downloaded => {
            let eps = app.db.downloaded_episodes();
            if eps.is_empty() {
                crate::ui::empty(ui, "No downloads", "Download episodes from a show's page to listen offline.");
            }
            episode_list(app, ui, &eps, true);
        }
    }
}

fn following(app: &mut App, ui: &mut egui::Ui, shows: &[Podcast]) {
    ui.horizontal(|ui| {
        ui.add(egui::TextEdit::singleline(&mut app.podcasts.rss_url).hint_text("Add by RSS feed URL").desired_width(320.0));
        if ui.add_enabled(!app.podcasts.adding && app.podcasts.rss_url.starts_with("http"), egui::Button::new("Follow")).clicked() {
            let url = app.podcasts.rss_url.trim().to_string();
            app.podcasts.rss_url.clear();
            follow(app, url, true);
        }
        if app.podcasts.adding || app.podcasts.refreshing {
            ui.spinner();
        }
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.menu_button("OPML", |ui| {
                if ui.button("Import…").clicked() {
                    ui.close();
                    if let Some(f) = rfd::FileDialog::new().add_filter("OPML", &["opml", "xml"]).pick_file() {
                        let feeds = podcasts::opml_feeds(&std::fs::read_to_string(f).unwrap_or_default());
                        let n = feeds.len();
                        for feed in feeds {
                            follow(app, feed, false);
                        }
                        app.toast(format!("Importing {n} shows…"));
                    }
                }
                if ui.button("Export…").clicked() {
                    ui.close();
                    if let Some(f) = rfd::FileDialog::new().set_file_name("podcasts.opml").save_file() {
                        let _ = std::fs::write(f, podcasts::opml_export(shows));
                    }
                }
            });
            if ui.add_enabled(!app.podcasts.refreshing && !shows.is_empty(), egui::Button::new("⟳ Refresh all")).clicked() {
                refresh(app, shows.to_vec());
            }
        });
    });
    ui.separator();
    if shows.is_empty() {
        crate::ui::empty(ui, "You don't follow any shows yet", "Find some in Discover, or paste an RSS feed above.");
        return;
    }
    egui::ScrollArea::vertical().show(ui, |ui| {
        ui.horizontal_wrapped(|ui| {
            for s in shows {
                let r = ui
                    .vertical(|ui| {
                        ui.set_width(150.0);
                        crate::ui::art(ui, Some(&s.artwork), 150.0);
                        ui.label(RichText::new(&s.title).strong());
                        ui.label(RichText::new(&s.author).small().weak());
                    })
                    .response
                    .interact(egui::Sense::click());
                if r.clicked() {
                    app.podcasts.open_show = Some(s.id);
                }
            }
        });
    });
}

fn show_page(app: &mut App, ui: &mut egui::Ui, p: &Podcast) {
    ui.horizontal(|ui| {
        if ui.button("← Back").clicked() {
            app.podcasts.open_show = None;
        }
    });
    ui.horizontal(|ui| {
        crate::ui::art(ui, Some(&p.artwork), 140.0);
        ui.vertical(|ui| {
            ui.heading(&p.title);
            ui.label(&p.author);
            if !p.categories.is_empty() {
                ui.label(RichText::new(&p.categories).small().weak());
            }
            ui.horizontal(|ui| {
                if ui.button("⟳ Refresh").clicked() {
                    refresh(app, vec![p.clone()]);
                }
                if ui.button("Copy feed URL").clicked() {
                    ui.ctx().copy_text(p.feed_url.clone());
                    app.toast("Feed URL copied");
                }
                if ui.button("Unfollow").clicked() {
                    app.db.unfollow(p.id);
                    app.podcasts.open_show = None;
                }
                if app.podcasts.refreshing {
                    ui.spinner();
                }
            });
            egui::CollapsingHeader::new("About").show(ui, |ui| {
                ui.label(&p.description);
            });
        });
    });
    ui.horizontal(|ui| {
        for (f, l) in [(EpFilter::All, "All"), (EpFilter::Downloaded, "Downloaded"), (EpFilter::Unplayed, "Unplayed")] {
            if ui.selectable_label(app.podcasts.filter == f, l).clicked() {
                app.podcasts.filter = f;
            }
        }
    });
    ui.separator();
    let eps: Vec<Episode> = app
        .db
        .episodes(p.id)
        .into_iter()
        .filter(|e| match app.podcasts.filter {
            EpFilter::All => true,
            EpFilter::Downloaded => e.status == "completed",
            EpFilter::Unplayed => !e.completed,
        })
        .collect();
    episode_list(app, ui, &eps, false);
}

fn episode_list(app: &mut App, ui: &mut egui::Ui, eps: &[Episode], show_names: bool) {
    let shows = app.podcasts.shows_cache.clone();
    let sources: Vec<Source> = eps.iter().map(|e| episode_source(e, shows.get(&e.podcast_id).unwrap_or(&Podcast::default()))).collect();
    let playing = app.player.current().map(|s| s.key.clone()).unwrap_or_default();
    egui::ScrollArea::vertical().show_rows(ui, 58.0, eps.len(), |ui, range| {
        for i in range {
            let e = &eps[i];
            let show = shows.get(&e.podcast_id).cloned().unwrap_or_default();
            let resume = app.db.position(&format!("episode:{}", e.id)).filter(|p| *p > 5.0);
            ui.horizontal(|ui| {
                ui.vertical(|ui| {
                    ui.set_width((ui.available_width() - 260.0).max(200.0));
                    let t = RichText::new(&e.title).strong();
                    let t = if playing == format!("episode:{}", e.id) { t.color(crate::ui::accent(ui)) } else if e.completed { t.weak() } else { t };
                    ui.label(t);
                    let mut meta = vec![];
                    if show_names {
                        meta.push(show.title.clone());
                    }
                    if let Some(ms) = e.publish_ms {
                        meta.push(crate::ui::date(ms));
                    }
                    if let Some(d) = e.duration_ms {
                        meta.push(match resume {
                            Some(p) => format!("{} left", fmt_time(d as f64 / 1000.0 - p)),
                            None => fmt_time(d as f64 / 1000.0),
                        });
                    }
                    if e.completed {
                        meta.push("played".into());
                    }
                    match e.status.as_str() {
                        "downloading" => meta.push(format!(
                            "downloading {}{}",
                            crate::config::human_bytes(e.downloaded as u64),
                            e.total.map(|t| format!(" / {}", crate::config::human_bytes(t as u64))).unwrap_or_default()
                        )),
                        "paused" => meta.push("download paused".into()),
                        "failed" => meta.push(format!("download failed: {}", e.error.clone().unwrap_or_default())),
                        "completed" => meta.push("⬇ downloaded".into()),
                        _ => {}
                    }
                    ui.label(RichText::new(meta.join(" · ")).small().weak());
                });
                if ui.button("▶").clicked() {
                    app.play(sources.clone(), i);
                }
                match e.status.as_str() {
                    "downloading" => {
                        if let Some(t) = e.total.filter(|t| *t > 0) {
                            ui.add(egui::ProgressBar::new(e.downloaded as f32 / t as f32).desired_width(60.0));
                        }
                        if ui.button("⏸").on_hover_text("Pause download").clicked() {
                            podcasts::pause_download(e.id);
                        }
                        if ui.button("✖").on_hover_text("Cancel").clicked() {
                            podcasts::cancel_download(&app.db, e.id);
                        }
                    }
                    "paused" | "failed" => {
                        if ui.button("⬇").on_hover_text("Resume download").clicked() {
                            podcasts::download(app.db.clone(), e.clone(), show.title.clone(), app.settings.podcasts_dir());
                        }
                        if ui.button("✖").on_hover_text("Cancel").clicked() {
                            podcasts::cancel_download(&app.db, e.id);
                        }
                    }
                    "completed" => {
                        if ui.button("🗑").on_hover_text("Delete download").clicked() {
                            podcasts::delete_download(&app.db, e);
                        }
                    }
                    _ => {
                        if ui.button("⬇").on_hover_text("Download").clicked() {
                            podcasts::download(app.db.clone(), e.clone(), show.title.clone(), app.settings.podcasts_dir());
                        }
                    }
                }
                ui.menu_button("•••", |ui| {
                    if ui.button("Play next").clicked() {
                        app.play_next(vec![sources[i].clone()]);
                        ui.close();
                    }
                    if ui.button("Add to queue").clicked() {
                        app.enqueue(vec![sources[i].clone()]);
                        ui.close();
                    }
                    if ui.button(if e.completed { "Mark unplayed" } else { "Mark played" }).clicked() {
                        app.db.set_completed(e.id, !e.completed);
                        ui.close();
                    }
                    if ui.button("Show notes").clicked() {
                        app.podcasts.notes = Some(e.clone());
                        ui.close();
                    }
                    if ui.button("Copy audio link").clicked() {
                        ui.ctx().copy_text(e.url.clone());
                        ui.close();
                    }
                });
            });
            ui.separator();
        }
    });
}

fn load(app: &mut App, title: String, work: impl FnOnce() -> Result<Vec<ShowResult>, String> + Send + 'static) {
    app.podcasts.loading = true;
    app.podcasts.results_title = title;
    app.bg(work, |app, r| {
        app.podcasts.loading = false;
        app.podcasts.results = Some(r);
    });
}

fn discover(app: &mut App, ui: &mut egui::Ui) {
    let cc = app.settings.podcast_country.clone();
    if app.podcasts.results.is_none() && !app.podcasts.loading {
        let c = cc.clone();
        load(app, "Top shows".into(), move || podcasts::charts(&c, 50));
    }
    ui.horizontal(|ui| {
        let r = crate::ui::search_box(ui, &mut app.podcasts.search, "Search podcasts");
        let enter = r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter));
        if (ui.button("Search").clicked() || enter) && !app.podcasts.search.trim().is_empty() {
            let (q, c) = (app.podcasts.search.trim().to_string(), cc.clone());
            app.podcasts.category = None;
            load(app, format!("Results for “{q}”"), move || podcasts::search(&q, &c));
        }
        if ui.button("Top charts").clicked() {
            app.podcasts.category = None;
            let c = cc.clone();
            load(app, "Top shows".into(), move || podcasts::charts(&c, 50));
        }
        egui::ComboBox::from_id_salt("pc-country").selected_text(format!("Region: {}", cc.to_uppercase())).show_ui(ui, |ui| {
            for c in ["us", "gb", "jp", "ca", "au", "de", "fr", "es", "it", "nl", "se", "br", "mx", "in", "kr", "ie", "nz"] {
                if ui.selectable_label(cc == c, c.to_uppercase()).clicked() {
                    app.settings.podcast_country = c.into();
                    app.podcasts.results = None;
                    app.save_settings();
                }
            }
        });
    });
    ui.horizontal_wrapped(|ui| {
        for c in podcasts::CATEGORIES {
            if ui.selectable_label(app.podcasts.category.as_deref() == Some(c), *c).clicked() {
                app.podcasts.category = Some(c.to_string());
                let (name, cc) = (c.to_string(), cc.clone());
                load(app, c.to_string(), move || podcasts::category(&name, &cc));
            }
        }
    });
    ui.separator();
    ui.label(RichText::new(&app.podcasts.results_title).strong());
    if app.podcasts.loading {
        ui.spinner();
        return;
    }
    let followed: Vec<String> = app.podcasts.shows_cache.values().map(|p| p.feed_url.clone()).collect();
    match app.podcasts.results.clone() {
        Some(Err(e)) => {
            if crate::ui::error(ui, &e) {
                app.podcasts.results = None;
            }
        }
        Some(Ok(list)) => {
            egui::ScrollArea::vertical().show_rows(ui, 64.0, list.len(), |ui, range| {
                for i in range {
                    let s = &list[i];
                    let r = ui
                        .horizontal(|ui| {
                            ui.label(RichText::new(format!("{}", i + 1)).weak());
                            crate::ui::art(ui, Some(&s.artwork), 56.0);
                            ui.vertical(|ui| {
                                ui.set_width((ui.available_width() - 160.0).max(200.0));
                                ui.label(RichText::new(&s.title).strong());
                                ui.label(RichText::new(format!("{} · {}", s.author, s.genre)).small().weak());
                            });
                            if followed.contains(&s.feed_url) {
                                ui.label(RichText::new("Following").weak());
                            } else if ui.button("Follow").clicked() {
                                follow(app, s.feed_url.clone(), false);
                            }
                        })
                        .response
                        .interact(egui::Sense::click());
                    if r.clicked() {
                        app.podcasts.preview = Some((s.clone(), None));
                    }
                }
            });
        }
        None => {}
    }
}

pub fn windows(app: &mut App, ctx: &egui::Context) {
    if let Some(e) = app.podcasts.notes.clone() {
        let mut open = true;
        egui::Window::new(&e.title).open(&mut open).default_size([480.0, 400.0]).show(ctx, |ui| {
            egui::ScrollArea::vertical().show(ui, |ui| {
                ui.label(&e.description);
            });
        });
        if !open {
            app.podcasts.notes = None;
        }
    }
    let Some((show, eps)) = app.podcasts.preview.clone() else { return };
    if eps.is_none() {
        app.podcasts.preview = Some((show.clone(), Some(Ok(vec![]))));
        let (id, cc) = (show.collection_id, app.settings.podcast_country.clone());
        let feed = show.feed_url.clone();
        app.bg(move || podcasts::preview(id, &cc), move |app, r| {
            if let Some((s, _)) = &app.podcasts.preview {
                if s.feed_url == feed {
                    app.podcasts.preview = Some((s.clone(), Some(r)));
                }
            }
        });
    }
    let mut open = true;
    egui::Window::new(&show.title).open(&mut open).default_width(480.0).show(ctx, |ui| {
        ui.horizontal(|ui| {
            crate::ui::art(ui, Some(&show.artwork), 110.0);
            ui.vertical(|ui| {
                ui.label(RichText::new(&show.author).strong());
                ui.label(RichText::new(format!("{} · {} episodes", show.genre, show.episode_count)).weak());
                ui.horizontal(|ui| {
                    if ui.button("Follow").clicked() {
                        follow(app, show.feed_url.clone(), false);
                    }
                    if ui.button("All episodes").clicked() {
                        follow(app, show.feed_url.clone(), true);
                    }
                    if ui.button("Copy feed").clicked() {
                        ui.ctx().copy_text(show.feed_url.clone());
                    }
                });
            });
        });
        ui.separator();
        ui.label(RichText::new("Latest episodes").strong());
        match app.podcasts.preview.as_ref().and_then(|p| p.1.clone()) {
            Some(Ok(list)) if list.is_empty() => {
                ui.spinner();
            }
            Some(Ok(list)) => {
                let sources: Vec<Source> = list
                    .iter()
                    .map(|e| Source {
                        key: format!("url:{}", e.url),
                        title: e.title.clone(),
                        subtitle: show.title.clone(),
                        uri: e.url.clone(),
                        art: Some(show.artwork.clone()),
                        kind: Kind::Episode,
                        live: false,
                        duration: e.duration_ms.map(|d| d as f64 / 1000.0),
                    })
                    .collect();
                for (i, e) in list.iter().enumerate() {
                    ui.horizontal(|ui| {
                        if ui.button("▶").clicked() {
                            app.play(sources.clone(), i);
                        }
                        if ui.button("+").on_hover_text("Add to queue").clicked() {
                            app.enqueue(vec![sources[i].clone()]);
                        }
                        ui.vertical(|ui| {
                            ui.label(RichText::new(&e.title).strong());
                            ui.label(
                                RichText::new(format!(
                                    "{} · {}",
                                    e.publish_ms.map(crate::ui::date).unwrap_or_default(),
                                    e.duration_ms.map(|d| fmt_time(d as f64 / 1000.0)).unwrap_or_default()
                                ))
                                .small()
                                .weak(),
                            );
                        });
                    });
                }
            }
            Some(Err(e)) => {
                ui.label(e);
            }
            None => {}
        }
    });
    if !open {
        app.podcasts.preview = None;
    }
}
