//! Settings tab and the first-run setup screen.

use egui::RichText;
use std::path::PathBuf;

use crate::app::{App, apply_theme};
use crate::audio::dsp::EqTarget;
use crate::downloads;
use crate::radio::Radiko;

pub struct SettingsUi {
    pub eq_target: EqTarget,
    radiko_status: Option<String>,
    testing: bool,
}

impl Default for SettingsUi {
    fn default() -> Self {
        SettingsUi { eq_target: EqTarget::Music, radiko_status: None, testing: false }
    }
}

fn pick_folder(start: &PathBuf) -> Option<PathBuf> {
    rfd::FileDialog::new().set_directory(start).pick_folder()
}

pub fn show(app: &mut App, ui: &mut egui::Ui) {
    let mut changed = false;
    egui::ScrollArea::vertical().show(ui, |ui| {
        ui.heading("Settings");

        section(ui, "Library", |ui| {
            ui.horizontal(|ui| {
                ui.label("Storage folder:");
                ui.monospace(app.settings.storage_dir.display().to_string());
                if ui.button("Change…").clicked() {
                    if let Some(p) = pick_folder(&app.settings.storage_dir) {
                        app.settings.storage_dir = p;
                        changed = true;
                        app.start_scan();
                    }
                }
            });
            ui.label("Extra folders to scan for music:");
            let mut remove = None;
            for (i, f) in app.settings.scan_folders.iter().enumerate() {
                ui.horizontal(|ui| {
                    ui.monospace(f.display().to_string());
                    if ui.small_button("Remove").clicked() {
                        remove = Some(i);
                    }
                });
            }
            if let Some(i) = remove {
                app.settings.scan_folders.remove(i);
                changed = true;
                app.start_scan();
            }
            ui.horizontal(|ui| {
                if ui.button("Add folder…").clicked() {
                    if let Some(p) = pick_folder(&app.settings.storage_dir) {
                        if !app.settings.scan_folders.contains(&p) {
                            app.settings.scan_folders.push(p);
                            changed = true;
                            app.start_scan();
                        }
                    }
                }
                if ui.add_enabled(app.scanning.is_none(), egui::Button::new("Rescan now")).clicked() {
                    app.start_scan();
                }
                if app.scanning.is_some() {
                    ui.spinner();
                    ui.label("Scanning…");
                }
            });
        });

        section(ui, "Appearance", |ui| {
            let a = ui.checkbox(&mut app.settings.dark_mode, "Dark mode").changed();
            let b = ui.checkbox(&mut app.settings.animations, "Animations").changed();
            if a || b {
                apply_theme(&app.ctx, &app.settings);
                changed = true;
            }
        });

        section(ui, "Sound", |ui| {
            if ui.button("Open equalizer").clicked() {
                app.show_eq = true;
            }
        });

        section(ui, "Radiko (Japanese radio)", |ui| {
            egui::Grid::new("radiko").num_columns(2).show(ui, |ui| {
                ui.label("Proxy address:");
                changed |= ui.add(egui::TextEdit::singleline(&mut app.settings.radiko_base).desired_width(360.0)).changed();
                ui.end_row();
                ui.label("Access key:");
                changed |= ui.add(egui::TextEdit::singleline(&mut app.settings.radiko_key).password(true).hint_text("built-in").desired_width(360.0)).changed();
                ui.end_row();
            });
            if changed {
                app.update_radiko_cfg();
            }
            ui.horizontal(|ui| {
                if ui.add_enabled(!app.prefs.testing, egui::Button::new("Test connection")).clicked() {
                    app.prefs.testing = true;
                    app.prefs.radiko_status = None;
                    let r = Radiko::new(&app.settings.radiko_base, &app.settings.radiko_key());
                    app.bg(
                        move || r.health().and_then(|_| r.area()),
                        |app, res| {
                            app.prefs.testing = false;
                            app.prefs.radiko_status = Some(match res {
                                Ok(area) => {
                                    app.settings.radiko_area = area.clone();
                                    app.save_settings();
                                    format!("✔ Connected. Your area: {area}")
                                }
                                Err(e) => format!("✖ {e}"),
                            });
                        },
                    );
                }
                if app.prefs.testing {
                    ui.spinner();
                }
                if let Some(s) = &app.prefs.radiko_status {
                    ui.label(s);
                }
            });
        });

        section(ui, "Downloads (yt-dlp)", |ui| {
            if app.downloads.tools.is_none() {
                super::downloads::check_tools(app);
            }
            let (ver, ff) = app.downloads.tools.clone().unwrap_or((None, false));
            ui.horizontal(|ui| {
                ui.label(format!("yt-dlp: {}", ver.clone().unwrap_or_else(|| "not installed".into())));
                let busy = app.downloads.tool_busy;
                if ver.is_none() {
                    if ui.add_enabled(!busy, egui::Button::new("Install")).clicked() {
                        super::downloads::install(app, false);
                    }
                } else if ui.add_enabled(!busy, egui::Button::new("Update")).clicked() {
                    app.downloads.tool_busy = true;
                    app.bg(downloads::update_ytdlp, |app, r| {
                        app.downloads.tool_busy = false;
                        app.toast(r.unwrap_or_else(|e| format!("Update failed: {e}")));
                        super::downloads::check_tools(app);
                    });
                }
                if busy {
                    ui.spinner();
                }
            });
            ui.horizontal(|ui| {
                ui.label(format!("ffmpeg: {}", if ff { "found" } else { "not found" }));
                if !ff {
                    if cfg!(windows) {
                        if ui.add_enabled(!app.downloads.tool_busy, egui::Button::new("Install")).clicked() {
                            super::downloads::install(app, true);
                        }
                    } else {
                        ui.label(RichText::new("install it with your package manager (e.g. sudo apt install ffmpeg)").weak());
                    }
                }
            });
            egui::Grid::new("dl").num_columns(2).show(ui, |ui| {
                ui.label("Default format:");
                egui::ComboBox::from_id_salt("fmt").selected_text(app.settings.ytdlp_format.clone()).show_ui(ui, |ui| {
                    for f in ["m4a", "mp3", "opus", "best"] {
                        changed |= ui.selectable_value(&mut app.settings.ytdlp_format, f.to_string(), f).changed();
                    }
                });
                ui.end_row();
                ui.label("Speed limit:");
                ui.horizontal(|ui| {
                    changed |= ui.selectable_value(&mut app.settings.ytdlp_rate_limit, String::new(), "Balanced (2 MB/s total)").changed();
                    changed |= ui.selectable_value(&mut app.settings.ytdlp_rate_limit, "none".to_string(), "Unlimited").changed();
                    changed |= ui.add(egui::TextEdit::singleline(&mut app.settings.ytdlp_rate_limit).hint_text("custom, e.g. 500K").desired_width(110.0)).changed();
                });
                ui.end_row();
                ui.label("Songs downloaded at once:");
                changed |= ui.add(egui::Slider::new(&mut app.settings.ytdlp_parallel, 1..=8)).changed();
                ui.end_row();
                ui.label("Pause between playlist items:");
                changed |= ui.add(egui::Slider::new(&mut app.settings.ytdlp_item_delay_secs, 0..=30).suffix(" s")).changed();
                ui.end_row();
                ui.label("Save downloads to:");
                ui.horizontal(|ui| {
                    let cur = app.settings.youtube_dir();
                    ui.monospace(match &app.settings.ytdlp_output_dir {
                        Some(p) => p.display().to_string(),
                        None => format!("{} (default)", cur.display()),
                    });
                    if ui.button("Change…").clicked() {
                        if let Some(p) = pick_folder(&cur) {
                            app.settings.ytdlp_output_dir = Some(p);
                            changed = true;
                        }
                    }
                    if app.settings.ytdlp_output_dir.is_some() && ui.button("Reset").clicked() {
                        app.settings.ytdlp_output_dir = None;
                        changed = true;
                    }
                });
                ui.end_row();
                ui.label("Check synced playlists every:");
                changed |= ui.add(egui::Slider::new(&mut app.settings.playlist_sync_hours, 1..=168).suffix(" h")).changed();
                ui.end_row();
            });
        });

        section(ui, "Podcasts", |ui| {
            ui.horizontal(|ui| {
                ui.label("Store region for charts and search:");
                changed |= ui.add(egui::TextEdit::singleline(&mut app.settings.podcast_country).desired_width(40.0)).changed();
                ui.label(RichText::new("two-letter code, e.g. us, gb, jp").weak());
            });
        });

        section(ui, "About", |ui| {
            ui.label(format!("ProjectAudio desktop {}", env!("CARGO_PKG_VERSION")));
            ui.label(RichText::new(format!("Data: {}", crate::config::data_dir().display())).weak());
        });
    });
    if changed {
        app.save_settings();
    }
}

fn section(ui: &mut egui::Ui, title: &str, body: impl FnOnce(&mut egui::Ui)) {
    ui.add_space(12.0);
    ui.label(RichText::new(title).strong().size(16.0));
    ui.separator();
    body(ui);
}

/// First run: choose where music lives.
pub fn setup_screen(app: &mut App, ui: &mut egui::Ui) {
    egui::CentralPanel::default().show(ui, |ui| {
        ui.add_space(60.0);
        ui.vertical_centered(|ui| {
            ui.heading(RichText::new("Welcome to ProjectAudio").size(28.0));
            ui.add_space(8.0);
            ui.label("Music, radio, podcasts and downloads in one place.");
            ui.add_space(24.0);
            ui.label("Your music, downloads and recordings are kept in:");
            ui.monospace(app.settings.storage_dir.display().to_string());
            if ui.button("Choose another folder…").clicked() {
                if let Some(p) = pick_folder(&app.settings.storage_dir) {
                    app.settings.storage_dir = p;
                }
            }
            ui.add_space(12.0);
            ui.label("Already have music somewhere else? Add it to the library:");
            for f in &app.settings.scan_folders {
                ui.monospace(f.display().to_string());
            }
            if ui.button("Add a music folder…").clicked() {
                if let Some(p) = pick_folder(&app.settings.storage_dir) {
                    if !app.settings.scan_folders.contains(&p) {
                        app.settings.scan_folders.push(p);
                    }
                }
            }
            ui.add_space(24.0);
            if ui.add(egui::Button::new(RichText::new("Get started").size(18.0).color(egui::Color32::BLACK)).fill(super::ACCENT)).clicked() {
                let _ = std::fs::create_dir_all(&app.settings.storage_dir);
                app.settings.setup_done = true;
                app.save_settings();
                app.start_scan();
            }
        });
    });
}
