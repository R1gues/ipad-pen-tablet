//! Windows host application entrypoint (Phase 0 shell).

use anyhow::Result;
use eframe::egui;

struct HostApp {
    target_fps: u32,
    bitrate_mbps: u32,
    status: String,
}

impl Default for HostApp {
    fn default() -> Self {
        Self {
            target_fps: 60,
            bitrate_mbps: 25,
            status: "Waiting for iPad Air M3 (USB-C / LAN)...".to_owned(),
        }
    }
}

impl eframe::App for HostApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        egui::CentralPanel::default().show(ctx, |ui| {
            ui.heading("iPad Pen Tablet — Windows Host");
            ui.add_space(8.0);

            ui.group(|ui| {
                ui.label(format!("Status: {}", self.status));
                ui.label("Display Mode: Mirror Monitor (1:1 Letterbox)");
                ui.label("Input Backend: Windows Ink (InjectSyntheticPointerInput)");
            });

            ui.add_space(12.0);
            ui.heading("Stream Settings");
            ui.add(egui::Slider::new(&mut self.target_fps, 30..=60).text("Target FPS"));
            ui.add(egui::Slider::new(&mut self.bitrate_mbps, 5..=60).text("Bitrate (Mbps)"));

            ui.add_space(12.0);
            ui.label("Phase 0 skeleton verified. Next: USB-C usbmuxd + DXGI capture.");
        });
    }
}

fn main() -> Result<()> {
    tracing_subscriber::fmt::init();
    tracing::info!("Starting iPad Pen Tablet Windows host");

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([460.0, 320.0])
            .with_min_inner_size([380.0, 260.0]),
        ..Default::default()
    };

    eframe::run_native(
        "iPad Pen Tablet Host",
        options,
        Box::new(|_cc| Ok(Box::<HostApp>::default())),
    )
    .map_err(|err| anyhow::anyhow!("failed to launch host UI: {err}"))
}
