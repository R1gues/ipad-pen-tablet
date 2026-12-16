//! Windows host application entrypoint (`egui`/`eframe` settings & status UI).

use std::time::Duration;

use anyhow::Result;
use eframe::egui;

use ipad_pen_host::capture::dxgi::{enumerate_monitors, MonitorInfo};
use ipad_pen_host::input::windows_ink::PencilButtonMapping;
use ipad_pen_host::session::{ConnectionMode, SessionConfig, SessionHandle, SessionStats};
use ipad_pen_host::transport::wifi::{
    clear_paired_tokens, detect_local_ipv4, generate_pairing_pin, DEFAULT_WIFI_PORT,
};

struct HostApp {
    connection_mode: ConnectionMode,
    wifi_pin: String,
    local_ip: String,
    monitors: Vec<MonitorInfo>,
    selected_monitor: usize,
    target_fps: u32,
    bitrate_mbps: u32,
    squeeze_mapping: PencilButtonMapping,
    double_tap_mapping: PencilButtonMapping,
    session: Option<SessionHandle>,
}

impl HostApp {
    fn new() -> Self {
        let monitors = enumerate_monitors().unwrap_or_default();
        let local_ip =
            detect_local_ipv4().map_or_else(|| "Unavailable".to_owned(), |ip| ip.to_string());
        Self {
            connection_mode: ConnectionMode::Usb,
            wifi_pin: generate_pairing_pin(),
            local_ip,
            monitors,
            selected_monitor: 0,
            target_fps: 60,
            bitrate_mbps: 25,
            squeeze_mapping: PencilButtonMapping::RightClick,
            double_tap_mapping: PencilButtonMapping::EraserKey,
            session: None,
        }
    }

    fn start_session(&mut self) {
        let (adapter_index, output_index) = self
            .monitors
            .get(self.selected_monitor)
            .map_or((0, 0), |m| (m.adapter_index, m.output_index));

        let config = SessionConfig {
            connection_mode: self.connection_mode,
            wifi_pin: self.wifi_pin.clone(),
            adapter_index,
            output_index,
            target_fps: self.target_fps,
            bitrate_mbps: self.bitrate_mbps,
            squeeze_mapping: self.squeeze_mapping,
            double_tap_mapping: self.double_tap_mapping,
        };
        self.session = Some(SessionHandle::start(config));
    }

    fn stop_session(&mut self) {
        if let Some(mut handle) = self.session.take() {
            handle.stop();
        }
    }
}

impl eframe::App for HostApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        ctx.request_repaint_after(Duration::from_millis(120));

        let stats: SessionStats = self
            .session
            .as_ref()
            .map_or_else(SessionStats::default, SessionHandle::stats_snapshot);
        let is_running = self.session.is_some();

        egui::CentralPanel::default().show(ctx, |ui| {
            ui.heading("iPad Pen Tablet — Windows Host");
            ui.add_space(6.0);

            ui.group(|ui| {
                ui.label(format!("Status: {}", stats.state));
                ui.label(format!("Stream: {}", stats.stream_resolution));
                ui.label(format!("Encoder: {}", stats.encoder_backend));
                ui.label(format!(
                    "Live Telemetry: {:.1} fps | {} pen pkts/s",
                    stats.actual_fps, stats.pen_packets_per_sec
                ));
                if let Some(pen) = stats.last_pen {
                    ui.label(format!(
                        "Pencil: x={} y={} pressure={}/1024 tilt=({}, {}) roll={}°",
                        pen.x_norm, pen.y_norm, pen.pressure, pen.tilt_x, pen.tilt_y, pen.twist
                    ));
                }
            });

            ui.add_space(10.0);
            ui.heading("Connection & Stream Settings");

            ui.add_enabled_ui(!is_running, |ui| {
                ui.horizontal(|ui| {
                    ui.label("Connection:");
                    ui.selectable_value(
                        &mut self.connection_mode,
                        ConnectionMode::Usb,
                        "USB-C Cable",
                    );
                    ui.selectable_value(
                        &mut self.connection_mode,
                        ConnectionMode::Wifi,
                        "Wireless (Wi-Fi)",
                    );
                });

                if self.connection_mode == ConnectionMode::Wifi {
                    ui.add_space(4.0);
                    ui.group(|ui| {
                        ui.horizontal(|ui| {
                            ui.label(format!("Local IP: {}:{}", self.local_ip, DEFAULT_WIFI_PORT));
                            if ui.button("Refresh IP").clicked() {
                                self.local_ip = detect_local_ipv4()
                                    .map_or_else(|| "Unavailable".to_owned(), |ip| ip.to_string());
                            }
                        });
                        ui.horizontal(|ui| {
                            ui.label("Pairing PIN:");
                            ui.monospace(egui::RichText::new(&self.wifi_pin).strong().size(18.0));
                            if ui.button("New PIN").clicked() {
                                self.wifi_pin = generate_pairing_pin();
                            }
                            if ui.button("Forget Paired iPads").clicked() {
                                clear_paired_tokens();
                            }
                        });
                    });
                }

                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    ui.label("Monitor:");
                    let current_label = self.monitors.get(self.selected_monitor).map_or_else(
                        || "Primary Display".to_owned(),
                        |m| format!("{} ({}x{})", m.name, m.rect.width, m.rect.height),
                    );
                    egui::ComboBox::from_id_salt("monitor_picker")
                        .selected_text(current_label)
                        .show_ui(ui, |ui| {
                            for (idx, m) in self.monitors.iter().enumerate() {
                                let label =
                                    format!("{} ({}x{})", m.name, m.rect.width, m.rect.height);
                                ui.selectable_value(&mut self.selected_monitor, idx, label);
                            }
                        });
                    if ui.button("Refresh").clicked() {
                        self.monitors = enumerate_monitors().unwrap_or_default();
                        self.selected_monitor = self
                            .selected_monitor
                            .min(self.monitors.len().saturating_sub(1));
                    }
                });

                ui.add(egui::Slider::new(&mut self.target_fps, 30..=60).text("Target FPS"));
                ui.add(egui::Slider::new(&mut self.bitrate_mbps, 5..=50).text("Bitrate (Mbps)"));

                ui.add_space(6.0);
                ui.horizontal(|ui| {
                    ui.label("Pencil Pro Squeeze:");
                    mapping_combo(ui, "squeeze_map", &mut self.squeeze_mapping);
                });
                ui.horizontal(|ui| {
                    ui.label("Pencil Pro Double-Tap:");
                    mapping_combo(ui, "double_tap_map", &mut self.double_tap_mapping);
                });
            });

            ui.add_space(14.0);
            ui.horizontal(|ui| {
                if is_running {
                    if ui.button("Stop Streaming").clicked() {
                        self.stop_session();
                    }
                } else {
                    let start_label = match self.connection_mode {
                        ConnectionMode::Usb => "Start USB-C Streaming",
                        ConnectionMode::Wifi => "Start Wireless (Wi-Fi) Server",
                    };
                    if ui.button(start_label).clicked() {
                        self.start_session();
                    }
                }
            });
        });
    }
}

fn mapping_combo(ui: &mut egui::Ui, id: &str, value: &mut PencilButtonMapping) {
    let label = |m: PencilButtonMapping| match m {
        PencilButtonMapping::RightClick => "Right-Click",
        PencilButtonMapping::Undo => "Undo (Ctrl+Z)",
        PencilButtonMapping::EraserKey => "Eraser Toggle (E)",
        PencilButtonMapping::None => "None",
    };
    egui::ComboBox::from_id_salt(id)
        .selected_text(label(*value))
        .show_ui(ui, |ui| {
            for opt in [
                PencilButtonMapping::RightClick,
                PencilButtonMapping::Undo,
                PencilButtonMapping::EraserKey,
                PencilButtonMapping::None,
            ] {
                ui.selectable_value(value, opt, label(opt));
            }
        });
}

fn main() -> Result<()> {
    tracing_subscriber::fmt::init();
    tracing::info!("Starting iPad Pen Tablet Windows host");

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([540.0, 500.0])
            .with_min_inner_size([460.0, 440.0]),
        ..Default::default()
    };

    eframe::run_native(
        "iPad Pen Tablet Host",
        options,
        Box::new(|_cc| Ok(Box::new(HostApp::new()))),
    )
    .map_err(|err| anyhow::anyhow!("failed to launch host UI: {err}"))
}
