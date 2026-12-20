#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod app;
mod audio;
mod config;
mod db;
mod downloads;
mod files;
mod net;
mod podcasts;
mod radio;
mod recorder;
mod scanner;
mod ui;

fn main() -> eframe::Result {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default().with_title("ProjectAudio").with_inner_size([1200.0, 780.0]).with_min_inner_size([760.0, 520.0]).with_app_id("projectaudio")
            .with_icon(eframe::icon_data::from_png_bytes(include_bytes!("../assets/icon.png")).expect("icon")),
        ..Default::default()
    };
    eframe::run_native("ProjectAudio", options, Box::new(|cc| Ok(Box::new(app::App::new(cc)))))
}
