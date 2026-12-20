//! Screens. Each tab keeps its own small state struct; actions that touch
//! the app are collected while drawing and applied afterwards.

pub mod downloads;
pub mod files;
pub mod music;
pub mod podcasts;
pub mod radio;
pub mod recordings;
pub mod settings;

use egui::{Color32, RichText, Vec2};

pub const ACCENT: Color32 = Color32::from_rgb(242, 169, 59);

/// Accent for text: the bright orange is unreadable on light backgrounds.
pub fn accent(ui: &egui::Ui) -> Color32 {
    if ui.visuals().dark_mode { ACCENT } else { Color32::from_rgb(150, 70, 0) }
}

/// Cover / logo, or a blank square when there is none or it can't be loaded.
pub fn art(ui: &mut egui::Ui, src: Option<&str>, size: f32) {
    let uri = src.filter(|s| !s.is_empty()).map(|s| if s.starts_with("http") || s.starts_with("file://") { s.to_string() } else { format!("file://{s}") });
    if let Some(u) = uri {
        let img = egui::Image::new(u).fit_to_exact_size(Vec2::splat(size)).maintain_aspect_ratio(true).corner_radius(6.0).show_loading_spinner(false);
        if img.load_for_size(ui.ctx(), Vec2::splat(size)).is_ok() {
            ui.add(img);
            return;
        }
    }
    let (r, _) = ui.allocate_exact_size(Vec2::splat(size), egui::Sense::hover());
    ui.painter().rect_filled(r, 6.0, ui.visuals().widgets.inactive.weak_bg_fill);
}

/// A row you can click anywhere; buttons inside it still get their own clicks.
pub fn click_row(ui: &mut egui::Ui, add: impl FnOnce(&mut egui::Ui)) -> egui::Response {
    let bg = ui.painter().add(egui::Shape::Noop);
    let r = ui.scope_builder(egui::UiBuilder::new().sense(egui::Sense::click()), |ui| ui.horizontal(add)).response;
    if r.hovered() {
        ui.painter().set(bg, egui::Shape::rect_filled(r.rect.expand(3.0), 6.0, ui.visuals().widgets.hovered.weak_bg_fill));
    }
    r.on_hover_cursor(egui::CursorIcon::PointingHand)
}

pub fn search_box(ui: &mut egui::Ui, text: &mut String, hint: &str) -> egui::Response {
    ui.add(egui::TextEdit::singleline(text).hint_text(format!("🔍 {hint}")).desired_width(260.0))
}

pub fn empty(ui: &mut egui::Ui, title: &str, body: &str) {
    ui.add_space(40.0);
    ui.vertical_centered(|ui| {
        ui.label(RichText::new(title).heading().weak());
        ui.label(RichText::new(body).weak());
    });
}

pub fn error(ui: &mut egui::Ui, msg: &str) -> bool {
    let mut retry = false;
    ui.add_space(20.0);
    ui.vertical_centered(|ui| {
        ui.label(RichText::new(msg).color(Color32::from_rgb(230, 100, 90)));
        retry = ui.button("Retry").clicked();
    });
    retry
}

pub fn date(ms: i64) -> String {
    chrono::DateTime::from_timestamp_millis(ms).map(|d| d.with_timezone(&chrono::Local).format("%Y-%m-%d").to_string()).unwrap_or_default()
}

pub fn date_time(ms: i64) -> String {
    chrono::DateTime::from_timestamp_millis(ms).map(|d| d.with_timezone(&chrono::Local).format("%Y-%m-%d %H:%M").to_string()).unwrap_or_default()
}

/// Opens a folder in the system file manager.
pub fn reveal(path: &std::path::Path) {
    let dir = if path.is_dir() { path } else { path.parent().unwrap_or(path) };
    let _ = open::that_detached(dir);
}
