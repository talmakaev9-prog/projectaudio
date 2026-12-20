//! Recordings: what is recording now, DVR timers, and saved recordings.

use egui::RichText;
use std::sync::atomic::Ordering;

use crate::app::{App, file_source};
use crate::config::{fmt_time, human_bytes};

#[derive(Default)]
pub struct RecordingsUi {
    rename: Option<(i64, String)>,
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    ui.heading("Radio recordings");
    ui.separator();
    list(app, ui);
}

/// Where recordings go, what is recording now, timers, saved recordings.
pub fn list(app: &mut App, ui: &mut egui::Ui) {
    let red = egui::Color32::from_rgb(220, 50, 40);
    let dir = app.settings.recordings_dir();
    ui.horizontal(|ui| {
        ui.label("Saved in");
        ui.monospace(dir.display().to_string());
        if ui.button("🗁 Open folder").clicked() {
            let _ = std::fs::create_dir_all(&dir);
            let _ = open::that(&dir);
        }
    });
    ui.add_space(6.0);
    egui::ScrollArea::vertical().show(ui, |ui| {
        // Recording now, or a button to start.
        let mut stop = None;
        let active: Vec<_> = app
            .recordings
            .iter()
            .filter(|r| !r.finished.load(Ordering::SeqCst))
            .map(|r| (r.db_id, r.station.clone(), r.title.clone(), r.started, r.bytes.load(Ordering::Relaxed)))
            .collect();
        egui::Frame::group(ui.style()).show(ui, |ui| {
            ui.set_width(ui.available_width());
            if active.is_empty() {
                let live = app.player.current().filter(|c| c.live).map(|c| c.title.clone());
                match live {
                    Some(name) => {
                        ui.horizontal(|ui| {
                            ui.label("Not recording.");
                            if ui.button(format!("⏺ Record {name}")).clicked() {
                                app.record_current();
                            }
                        });
                    }
                    None => {
                        ui.label(RichText::new("Not recording. Play a station, then press ⏺ Record in the player bar, or schedule a recording from a station's right-click menu.").weak());
                    }
                }
            } else {
                for (db_id, station, title, started, bytes) in &active {
                    ui.horizontal(|ui| {
                        let blink = (ui.input(|i| i.time) * 2.0) as i64 % 2 == 0;
                        ui.label(RichText::new(if blink { "● REC" } else { "○ REC" }).color(red).strong());
                        ui.label(RichText::new(station).strong());
                        if !title.is_empty() {
                            ui.label(title);
                        }
                        ui.label(RichText::new(format!("{} · {}", fmt_time(started.elapsed().as_secs_f64()), human_bytes(*bytes))).monospace());
                        if ui.add(egui::Button::new(RichText::new("■ Stop recording").color(egui::Color32::WHITE).strong()).fill(red)).clicked() {
                            stop = Some(*db_id);
                        }
                    });
                }
                ui.ctx().request_repaint_after(std::time::Duration::from_millis(500));
            }
        });
        ui.add_space(8.0);
        if let Some(id) = stop {
            app.stop_recording(id);
        }
        // Timers
        let timers = app.settings.dvr_timers.clone();
        ui.horizontal(|ui| {
            ui.label(RichText::new("Scheduled").strong());
            ui.label(RichText::new("Add timers from a station's menu (right-click) or a Radiko schedule.").small().weak());
            if timers.iter().any(|t| t.status != "scheduled" && t.status != "recording") && ui.button("Clear finished").clicked() {
                app.settings.dvr_timers.retain(|t| t.status == "scheduled" || t.status == "recording");
                app.save_settings();
            }
        });
        if timers.is_empty() {
            ui.label(RichText::new("No timers.").weak());
        }
        for t in timers.iter().rev() {
            ui.horizontal(|ui| {
                ui.label(RichText::new(crate::ui::date_time(t.start_ms)).monospace());
                ui.label(RichText::new(&t.station_name).strong());
                ui.label(&t.title);
                let status = match t.status.as_str() {
                    "scheduled" if t.timefree.is_some() => "saves after the show".to_string(),
                    s => s.to_string(),
                };
                ui.label(RichText::new(status).color(crate::ui::accent(ui)));
                if !t.note.is_empty() {
                    ui.label(RichText::new(&t.note).small().weak());
                }
                if t.status == "scheduled" && ui.button("Cancel").clicked() {
                    app.set_timer_status(t.id, "cancelled", "");
                    app.save_settings();
                }
            });
        }
        ui.add_space(8.0);
        ui.label(RichText::new("Saved recordings").strong());
        let recs = app.db.recordings();
        if recs.is_empty() {
            ui.label(RichText::new("Recordings you make from the player or timers show up here.").weak());
        }
        for r in recs {
            ui.horizontal(|ui| {
                let exists = std::path::Path::new(&r.path).exists();
                if let Some((id, name)) = &mut app.recs.rename {
                    if *id == r.id {
                        ui.text_edit_singleline(name);
                        if ui.button("Save").clicked() {
                            match crate::files::rename(std::path::Path::new(&r.path), name) {
                                Ok(to) => app.db.move_path(&r.path, &to.to_string_lossy()),
                                Err(e) => app.toast(e),
                            }
                            app.recs.rename = None;
                        }
                        return;
                    }
                }
                if ui.add_enabled(exists && r.status != "recording", egui::Button::new("▶")).clicked() {
                    let src = file_source(&app.db, std::path::Path::new(&r.path));
                    app.play(vec![src], 0);
                }
                ui.vertical(|ui| {
                    ui.label(RichText::new(format!("{} {}", r.station, if r.title.is_empty() { String::new() } else { format!("· {}", r.title) })).strong());
                    let live = app.recordings.iter().find(|a| a.db_id == r.id && !a.finished.load(Ordering::SeqCst));
                    let dur = r.stopped_ms.map(|s| fmt_time((s - r.started_ms) as f64 / 1000.0)).unwrap_or_else(|| "recording now".into());
                    let size = live.map(|a| a.bytes.load(Ordering::Relaxed)).unwrap_or(r.size as u64);
                    let status = match r.status.as_str() {
                        "done" => "",
                        "recording" => " · ● recording",
                        "failed" => " · failed (no audio was received)",
                        _ => "",
                    };
                    ui.label(RichText::new(format!("{} · {} · {}{status}", crate::ui::date_time(r.started_ms), dur, human_bytes(size))).small().weak());
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if r.status != "recording" && ui.button("🗑").clicked() {
                        let _ = std::fs::remove_file(&r.path);
                        app.db.delete_recording(r.id);
                    }
                    if exists && r.status != "recording" && ui.button("✏").on_hover_text("Rename file").clicked() {
                        let stem = std::path::Path::new(&r.path).file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
                        app.recs.rename = Some((r.id, stem));
                    }
                    if exists && ui.button("Show").clicked() {
                        crate::ui::reveal(std::path::Path::new(&r.path));
                    }
                });
            });
        }
    });
}
