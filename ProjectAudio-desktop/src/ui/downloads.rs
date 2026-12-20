//! Downloads: paste a YouTube link, look at it, queue it.

use egui::RichText;

use crate::app::App;
use crate::config::PlaylistSync;
use crate::downloads::{self, JobKind, JobStatus, MediaInfo};

#[derive(Default)]
pub struct DownloadsUi {
    url: String,
    info: Option<Result<MediaInfo, String>>,
    fetching: bool,
    format: String,
    format_id: Option<String>,
    whole_playlist: bool,
    keep_in_sync: bool,
    pub tools: Option<(Option<String>, bool)>,
    pub tool_busy: bool,
}

pub fn check_tools(app: &mut App) {
    app.downloads.tools = Some((None, downloads::ffmpeg_dir().is_some()));
    app.bg(|| (downloads::version().ok(), downloads::ffmpeg_dir().is_some()), |app, t| app.downloads.tools = Some(t));
}

pub fn install(app: &mut App, ffmpeg: bool) {
    app.downloads.tool_busy = true;
    app.bg(
        move || if ffmpeg { downloads::install_ffmpeg().map(|_| "ffmpeg installed".to_string()) } else { downloads::install_ytdlp().map(|v| format!("yt-dlp {v} installed")) },
        |app, r| {
            app.downloads.tool_busy = false;
            match r {
                Ok(m) => app.toast(m),
                Err(e) => app.toast(format!("Install failed: {e}")),
            }
            check_tools(app);
        },
    );
}

fn fetch(app: &mut App) {
    let url = app.downloads.url.trim().to_string();
    if url.is_empty() {
        return;
    }
    app.downloads.fetching = true;
    app.downloads.info = None;
    app.downloads.format_id = None;
    app.bg(move || downloads::fetch_info(&url), |app, r| {
        app.downloads.fetching = false;
        if let Ok(i) = &r {
            // Playlist links turn "whole playlist" on.
            app.downloads.whole_playlist = i.is_playlist;
        }
        app.downloads.info = Some(r);
    });
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    if app.downloads.format.is_empty() {
        app.downloads.format = app.settings.ytdlp_format.clone();
    }
    if app.downloads.tools.is_none() {
        check_tools(app);
    }
    ui.horizontal(|ui| {
        ui.heading("Downloads");
        ui.label(RichText::new("YouTube audio").weak());
    });
    ui.separator();
    let (ver, has_ff) = app.downloads.tools.clone().unwrap_or((None, false));
    if downloads::ytdlp_path().is_none() {
        egui::Frame::group(ui.style()).show(ui, |ui| {
            ui.label(RichText::new("yt-dlp isn't installed").strong());
            ui.label("ProjectAudio uses yt-dlp to download audio. Install the latest copy from GitHub (about 20 MB).");
            if ui.add_enabled(!app.downloads.tool_busy, egui::Button::new("Install yt-dlp")).clicked() {
                install(app, false);
            }
            if app.downloads.tool_busy {
                ui.spinner();
            }
        });
        return;
    }
    if !has_ff {
        ui.horizontal(|ui| {
            ui.label(RichText::new("ffmpeg not found: files are saved as they come (M4A), without conversion or embedded covers.").weak());
            if cfg!(windows) && ui.add_enabled(!app.downloads.tool_busy, egui::Button::new("Install ffmpeg")).clicked() {
                install(app, true);
            }
            if app.downloads.tool_busy {
                ui.spinner();
            }
        });
    }
    ui.horizontal(|ui| {
        let r = ui.add(egui::TextEdit::singleline(&mut app.downloads.url).hint_text("Paste a YouTube link").desired_width(480.0));
        if (r.lost_focus() && ui.input(|i| i.key_pressed(egui::Key::Enter))) || ui.button("Look up").clicked() {
            fetch(app);
        }
        if ui.button("Paste").clicked() {
            ui.ctx().send_viewport_cmd(egui::ViewportCommand::RequestPaste);
            r.request_focus();
        }
        if app.downloads.fetching {
            ui.spinner();
        }
    });
    ui.label(RichText::new(format!("Saves to {}  ·  yt-dlp {}", app.settings.youtube_dir().parent().map(|p| p.display().to_string()).unwrap_or_default(), ver.unwrap_or_default())).small().weak());
    match app.downloads.info.clone() {
        Some(Err(e)) => {
            ui.label(RichText::new(e).color(egui::Color32::from_rgb(230, 100, 90)));
        }
        Some(Ok(info)) => info_card(app, ui, &info, has_ff),
        None => {}
    }
    ui.separator();
    jobs(app, ui);
    syncs(app, ui);
}

fn info_card(app: &mut App, ui: &mut egui::Ui, info: &MediaInfo, has_ff: bool) {
    egui::Frame::group(ui.style()).show(ui, |ui| {
        ui.horizontal(|ui| {
            if !info.thumbnail.is_empty() {
                ui.add(egui::Image::new(info.thumbnail.clone()).fit_to_exact_size(egui::vec2(160.0, 90.0)).corner_radius(6.0));
            }
            ui.vertical(|ui| {
                ui.label(RichText::new(&info.title).strong().size(16.0));
                let mut meta = vec![info.uploader.clone()];
                if info.is_playlist {
                    meta.push(format!("{} items", info.entry_count));
                }
                if let Some(d) = info.duration {
                    meta.push(crate::config::fmt_time(d));
                }
                ui.label(RichText::new(meta.join(" · ")).weak());
            });
        });
        ui.separator();
        let d = &mut app.downloads;
        {
            ui.horizontal(|ui| {
                ui.label("Format");
                for (k, l) in [("best", "Best (original)"), ("m4a", "M4A"), ("opus", "Opus"), ("mp3", "MP3")] {
                    let ok = has_ff || k == "best" || k == "m4a";
                    if ui.add_enabled(ok, egui::Button::selectable(d.format == k && d.format_id.is_none(), l)).on_disabled_hover_text("Needs ffmpeg").clicked() {
                        d.format = k.into();
                        d.format_id = None;
                    }
                }
                if !info.formats.is_empty() && !info.is_playlist {
                    egui::ComboBox::from_id_salt("stream").selected_text(d.format_id.clone().map(|f| format!("Stream {f}")).unwrap_or_else(|| "Specific stream…".into())).show_ui(ui, |ui| {
                        for f in &info.formats {
                            if ui.selectable_label(d.format_id.as_deref() == Some(&f.id), &f.label).clicked() {
                                d.format_id = Some(f.id.clone());
                            }
                        }
                    });
                }
            });
            ui.horizontal(|ui| {
                if info.is_playlist || info.url.contains("list=") {
                    ui.checkbox(&mut d.whole_playlist, "Whole playlist");
                    if d.whole_playlist {
                        ui.checkbox(&mut d.keep_in_sync, "Keep this playlist in sync");
                    }
                }
            });
        }
        if ui.button(RichText::new("⬇ Download").strong()).clicked() {
            let kind = JobKind::YouTube { format: d.format.clone(), format_id: d.format_id.clone(), whole_playlist: d.whole_playlist, only_ids: None };
            let sync = d.keep_in_sync && d.whole_playlist;
            app.dl.enqueue(&info.url, &info.title, kind, sync, app.dl_env());
            if sync && !app.settings.playlist_syncs.iter().any(|p| p.url == info.url) {
                app.settings.playlist_syncs.push(PlaylistSync { url: info.url.clone(), title: info.title.clone(), format: app.downloads.format.clone(), auto: true, last_sync: crate::config::now_ms() });
                app.save_settings();
            }
            app.downloads.info = None;
            app.downloads.url.clear();
        }
    });
}

fn jobs(app: &mut App, ui: &mut egui::Ui) {
    let jobs = app.dl.snapshot();
    ui.horizontal(|ui| {
        ui.label(RichText::new("Queue").strong());
        ui.label("Songs at once:");
        if ui.add(egui::DragValue::new(&mut app.settings.ytdlp_parallel).range(1..=8)).changed() {
            app.save_settings();
        }
        if jobs.iter().any(|j| matches!(j.status, JobStatus::Done | JobStatus::Cancelled)) && ui.button("Clear finished").clicked() {
            app.dl.clear_finished();
        }
        if jobs.iter().any(|j| matches!(j.status, JobStatus::Queued | JobStatus::Running)) && ui.button("Pause all").clicked() {
            for j in &jobs {
                app.dl.pause(j.id);
            }
        }
        if jobs.iter().any(|j| j.status == JobStatus::Paused) && ui.button("Resume all").clicked() {
            for j in jobs.iter().filter(|j| j.status == JobStatus::Paused) {
                app.dl.resume(j.id, app.dl_env());
            }
        }
    });
    if jobs.is_empty() {
        ui.label(RichText::new("Nothing queued.").weak());
    }
    egui::ScrollArea::vertical().id_salt("jobs").max_height(ui.available_height() * 0.6).show(ui, |ui| {
        for j in jobs.iter().rev() {
            egui::Frame::group(ui.style()).show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.label(RichText::new(&j.title).strong());
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        match &j.status {
                            JobStatus::Running | JobStatus::Queued => {
                                if ui.button("✖").on_hover_text("Cancel").clicked() {
                                    app.dl.cancel(j.id);
                                }
                                if ui.button("⏸").on_hover_text("Pause").clicked() {
                                    app.dl.pause(j.id);
                                }
                            }
                            JobStatus::Paused | JobStatus::Failed(_) | JobStatus::Cancelled => {
                                if ui.button("🗑").on_hover_text("Remove").clicked() {
                                    app.dl.remove(j.id);
                                }
                                if ui.button(if j.status == JobStatus::Paused { "▶ Resume" } else { "Retry" }).clicked() {
                                    app.dl.resume(j.id, app.dl_env());
                                }
                            }
                            JobStatus::Done => {
                                if ui.button("🗑").clicked() {
                                    app.dl.remove(j.id);
                                }
                                if !j.saved.is_empty() && ui.button("Show").clicked() {
                                    crate::ui::reveal(&j.saved[0]);
                                }
                            }
                        }
                        if !j.failed.is_empty() && !matches!(j.status, JobStatus::Running) && ui.button(format!("Retry failed ({})", j.failed.len())).clicked() {
                            app.dl.retry_failed(j.id, app.dl_env());
                        }
                    });
                });
                let mut line = vec![];
                if j.items > 1 {
                    line.push(format!("Item {} of {}", j.item, j.items));
                }
                if !j.current.is_empty() && j.status == JobStatus::Running {
                    line.push(j.current.clone());
                }
                match &j.status {
                    JobStatus::Failed(e) => line.push(format!("Failed: {e}")),
                    _ => line.push(j.stage.clone()),
                }
                if j.status == JobStatus::Running {
                    if let Some(s) = &j.progress.speed {
                        line.push(s.clone());
                    }
                    if let Some(e) = &j.progress.eta {
                        line.push(format!("ETA {e}"));
                    }
                }
                ui.label(RichText::new(line.join(" · ")).small());
                if j.status == JobStatus::Running {
                    ui.add(egui::ProgressBar::new(j.progress.percent / 100.0).show_percentage());
                }
                let mut tail = vec![];
                if !j.saved.is_empty() {
                    tail.push(format!("{} saved", j.saved.len()));
                }
                if !j.failed.is_empty() {
                    tail.push(format!("{} failed", j.failed.len()));
                }
                if !tail.is_empty() {
                    ui.label(RichText::new(tail.join(" · ")).small().weak());
                }
                if !j.failed.is_empty() {
                    egui::CollapsingHeader::new(format!("Why {} failed", if j.failed.len() == 1 { "1 song".to_string() } else { format!("{} songs", j.failed.len()) })).id_salt(("failed", j.id)).default_open(true).show(ui, |ui| {
                        for (_, title, why) in &j.failed {
                            ui.horizontal_wrapped(|ui| {
                                ui.label(RichText::new(title).strong());
                                ui.label(RichText::new(why).color(egui::Color32::from_rgb(230, 120, 100)));
                            });
                        }
                        if ui.button("Copy all reasons").clicked() {
                            ui.ctx().copy_text(j.failed.iter().map(|f| format!("{}: {}", f.1, f.2)).collect::<Vec<_>>().join("\n"));
                        }
                    });
                }
            });
        }
    });
}

fn syncs(app: &mut App, ui: &mut egui::Ui) {
    if app.settings.playlist_syncs.is_empty() {
        return;
    }
    ui.separator();
    ui.horizontal(|ui| {
        ui.label(RichText::new("Playlists kept in sync").strong());
        if ui.button("Sync all now").clicked() {
            app.sync_due_playlists(true);
        }
        egui::ComboBox::from_id_salt("sync-int").selected_text(format!("Every {} h", app.settings.playlist_sync_hours)).show_ui(ui, |ui| {
            for h in [6u64, 12, 24, 48, 168] {
                if ui.selectable_value(&mut app.settings.playlist_sync_hours, h, if h == 168 { "Every week".to_string() } else { format!("Every {h} h") }).clicked() {
                    app.save_settings();
                }
            }
        });
    });
    let mut remove = None;
    let mut sync_now = None;
    for (i, p) in app.settings.playlist_syncs.iter_mut().enumerate() {
        ui.horizontal(|ui| {
            ui.checkbox(&mut p.auto, "");
            ui.label(&p.title);
            ui.label(RichText::new(format!("last sync {}", crate::ui::date_time(p.last_sync))).small().weak());
            if ui.button("Sync now").clicked() {
                sync_now = Some(i);
            }
            if ui.button("Remove").clicked() {
                remove = Some(i);
            }
        });
    }
    if let Some(i) = sync_now {
        let p = app.settings.playlist_syncs[i].clone();
        let kind = JobKind::YouTube { format: p.format.clone(), format_id: None, whole_playlist: true, only_ids: None };
        app.dl.enqueue(&p.url, &format!("Sync: {}", p.title), kind, false, app.dl_env());
        app.settings.playlist_syncs[i].last_sync = crate::config::now_ms();
        app.save_settings();
    }
    if let Some(i) = remove {
        app.settings.playlist_syncs.remove(i);
        app.save_settings();
    }
}
