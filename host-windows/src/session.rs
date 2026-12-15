//! Background USB-C streaming + Windows Ink input session supervisor.

use std::io::BufWriter;
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use tracing::{error, info, warn};

use crate::capture::dxgi::{CaptureError, CaptureStatus, DxgiCapturer};
use crate::encode::mf_h264::MfH264Encoder;
use crate::input::windows_ink::{
    inject_action, MonitorRect, PencilButtonMapping, WindowsInkInjector,
};
use crate::protocol::{
    read_frame, write_frame, write_video_frame, ActionEvent, MessageType, PenEvent, StreamConfig,
    VideoFrameHeader, DEFAULT_USB_PORT,
};
use crate::transport::usbmux;

/// User-selected configuration for a streaming session.
#[derive(Debug, Clone)]
pub struct SessionConfig {
    pub adapter_index: u32,
    pub output_index: u32,
    pub target_fps: u32,
    pub bitrate_mbps: u32,
    pub squeeze_mapping: PencilButtonMapping,
    pub double_tap_mapping: PencilButtonMapping,
}

/// Live session telemetry displayed in the host UI.
#[derive(Debug, Clone)]
pub struct SessionStats {
    pub state: String,
    pub encoder_backend: String,
    pub stream_resolution: String,
    pub actual_fps: f32,
    pub pen_packets_per_sec: u32,
    pub last_pen: Option<PenEvent>,
}

impl Default for SessionStats {
    fn default() -> Self {
        Self {
            state: "Idle — click Start to connect over USB-C".to_owned(),
            encoder_backend: "-".to_owned(),
            stream_resolution: "-".to_owned(),
            actual_fps: 0.0,
            pen_packets_per_sec: 0,
            last_pen: None,
        }
    }
}

/// Handle to a running background streaming session.
pub struct SessionHandle {
    stop_flag: Arc<AtomicBool>,
    stats: Arc<Mutex<SessionStats>>,
    worker: Option<JoinHandle<()>>,
}

impl SessionHandle {
    /// Spawns a new streaming supervisor thread.
    #[must_use]
    pub fn start(config: SessionConfig) -> Self {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let stats = Arc::new(Mutex::new(SessionStats {
            state: "Searching for USB-C iPad via usbmuxd...".to_owned(),
            ..Default::default()
        }));

        let worker_stop = Arc::clone(&stop_flag);
        let worker_stats = Arc::clone(&stats);

        let worker = thread::spawn(move || {
            supervisor_loop(&config, &worker_stop, &worker_stats);
        });

        Self {
            stop_flag,
            stats,
            worker: Some(worker),
        }
    }

    /// Returns a snapshot of current session telemetry.
    #[must_use]
    pub fn stats_snapshot(&self) -> SessionStats {
        self.stats.lock().map(|s| s.clone()).unwrap_or_default()
    }

    /// Signals the session to stop and joins the background thread.
    pub fn stop(&mut self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for SessionHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

fn set_state(stats: &Arc<Mutex<SessionStats>>, state: impl Into<String>) {
    if let Ok(mut guard) = stats.lock() {
        guard.state = state.into();
    }
}

fn supervisor_loop(
    config: &SessionConfig,
    stop: &Arc<AtomicBool>,
    stats: &Arc<Mutex<SessionStats>>,
) {
    while !stop.load(Ordering::Relaxed) {
        let devices = match usbmux::list_usb_devices() {
            Ok(list) => list,
            Err(err) => {
                set_state(stats, format!("usbmuxd error: {err}"));
                thread::sleep(Duration::from_secs(1));
                continue;
            }
        };

        let Some(device) = devices.first() else {
            set_state(
                stats,
                "Waiting for iPad Air M3 over USB-C (plug in & Trust This Computer)...",
            );
            thread::sleep(Duration::from_millis(800));
            continue;
        };

        set_state(
            stats,
            format!(
                "Found iPad (ID {}) — connecting to app on port {}...",
                device.device_id, DEFAULT_USB_PORT
            ),
        );

        let stream = match usbmux::connect_device_port(device.device_id, DEFAULT_USB_PORT) {
            Ok(s) => s,
            Err(err) => {
                set_state(
                    stats,
                    format!("Open iPad Pen Tablet app on your iPad ({err})"),
                );
                thread::sleep(Duration::from_millis(900));
                continue;
            }
        };

        info!(device_id = device.device_id, "Connected to iPad over USB-C");
        if let Err(err) = run_connected_session(stream, config, stop, stats) {
            warn!(error = %err, "Streaming session ended");
            set_state(stats, format!("Disconnected: {err} — reconnecting..."));
        }

        if !stop.load(Ordering::Relaxed) {
            thread::sleep(Duration::from_millis(500));
        }
    }

    set_state(stats, "Stopped");
}

fn run_connected_session(
    stream: TcpStream,
    config: &SessionConfig,
    stop: &Arc<AtomicBool>,
    stats: &Arc<Mutex<SessionStats>>,
) -> anyhow::Result<()> {
    let mut capturer = DxgiCapturer::new(config.adapter_index, config.output_index)?;
    let monitor_rect = capturer.rect;
    let width = capturer.width;
    let height = capturer.height;
    let bitrate_bps = config.bitrate_mbps.saturating_mul(1_000_000);

    let mut encoder = MfH264Encoder::new(width, height, config.target_fps, bitrate_bps)?;

    if let Ok(mut guard) = stats.lock() {
        guard.state = "Connected over USB-C — streaming".to_owned();
        guard.encoder_backend = encoder.backend_name.clone();
        guard.stream_resolution = format!("{width}x{height} @ {} fps", config.target_fps);
    }

    let reader_stream = stream.try_clone()?;
    let mut writer = BufWriter::with_capacity(256 * 1024, stream);

    let stream_cfg = StreamConfig {
        width: width as u16,
        height: height as u16,
        fps: config.target_fps as u16,
        codec: StreamConfig::CODEC_H264,
        bitrate_kbps: config.bitrate_mbps * 1000,
    };
    write_frame(&mut writer, MessageType::StreamConfig, &stream_cfg.encode())?;
    std::io::Write::flush(&mut writer)?;

    let session_alive = Arc::new(AtomicBool::new(true));
    let idr_requested = Arc::new(AtomicBool::new(true));

    let rx_alive = Arc::clone(&session_alive);
    let rx_stop = Arc::clone(stop);
    let rx_idr = Arc::clone(&idr_requested);
    let rx_stats = Arc::clone(stats);
    let squeeze_mapping = config.squeeze_mapping;
    let double_tap_mapping = config.double_tap_mapping;

    let input_thread = thread::spawn(move || {
        run_input_receiver(
            reader_stream,
            monitor_rect,
            squeeze_mapping,
            double_tap_mapping,
            &rx_alive,
            &rx_stop,
            &rx_idr,
            &rx_stats,
        );
    });

    let frame_interval = Duration::from_secs_f64(1.0 / f64::from(config.target_fps.max(1)));
    let start_time = Instant::now();
    let mut nv12_buf = Vec::new();
    let mut frame_id = 0u32;
    let mut fps_window_start = Instant::now();
    let mut fps_frame_count = 0u32;

    let loop_result: anyhow::Result<()> = (|| {
        while !stop.load(Ordering::Relaxed) && session_alive.load(Ordering::Relaxed) {
            let tick_start = Instant::now();

            let status = match capturer.capture_nv12(16, &mut nv12_buf) {
                Ok(status) => status,
                Err(CaptureError::AccessLost) => {
                    warn!("DXGI access lost — recreating Desktop Duplication");
                    capturer = DxgiCapturer::new(config.adapter_index, config.output_index)?;
                    idr_requested.store(true, Ordering::Relaxed);
                    continue;
                }
                Err(err) => return Err(err.into()),
            };

            let force_idr = idr_requested.swap(false, Ordering::Relaxed);
            if status == CaptureStatus::Timeout && (!force_idr || nv12_buf.is_empty()) {
                continue;
            }

            let pts_us = start_time.elapsed().as_micros() as u64;
            let pts_100ns = (pts_us * 10) as i64;

            if let Some(encoded) = encoder.encode_nv12(&nv12_buf, pts_100ns, force_idr)? {
                frame_id = frame_id.wrapping_add(1);
                let header = VideoFrameHeader {
                    frame_id,
                    pts_us,
                    flags: if encoded.is_keyframe {
                        VideoFrameHeader::FLAG_KEYFRAME
                    } else {
                        0
                    },
                };
                write_video_frame(&mut writer, header, &encoded.data)?;
                std::io::Write::flush(&mut writer)?;

                fps_frame_count += 1;
                let elapsed = fps_window_start.elapsed();
                if elapsed >= Duration::from_secs(1) {
                    let fps = fps_frame_count as f32 / elapsed.as_secs_f32();
                    if let Ok(mut guard) = stats.lock() {
                        guard.actual_fps = fps;
                    }
                    fps_frame_count = 0;
                    fps_window_start = Instant::now();
                }
            }

            if let Some(remaining) = frame_interval.checked_sub(tick_start.elapsed()) {
                thread::sleep(remaining);
            }
        }
        Ok(())
    })();

    session_alive.store(false, Ordering::Relaxed);
    let _ = writer.get_ref().shutdown(std::net::Shutdown::Both);
    let _ = input_thread.join();

    loop_result
}

#[allow(clippy::too_many_arguments)]
fn run_input_receiver(
    mut stream: TcpStream,
    monitor: MonitorRect,
    squeeze_mapping: PencilButtonMapping,
    double_tap_mapping: PencilButtonMapping,
    session_alive: &Arc<AtomicBool>,
    stop: &Arc<AtomicBool>,
    idr_requested: &Arc<AtomicBool>,
    stats: &Arc<Mutex<SessionStats>>,
) {
    let mut injector = match WindowsInkInjector::new() {
        Ok(inj) => inj,
        Err(err) => {
            error!(error = %err, "Failed to initialize Windows Ink synthetic pen");
            session_alive.store(false, Ordering::Relaxed);
            return;
        }
    };

    let mut payload = Vec::with_capacity(64);
    let mut pen_window_start = Instant::now();
    let mut pen_count = 0u32;

    while !stop.load(Ordering::Relaxed) && session_alive.load(Ordering::Relaxed) {
        let header = match read_frame(&mut stream, &mut payload) {
            Ok(h) => h,
            Err(err) => {
                if session_alive.load(Ordering::Relaxed) && !stop.load(Ordering::Relaxed) {
                    warn!(error = %err, "Input receiver disconnected");
                }
                break;
            }
        };

        match header.msg_type {
            MessageType::PenEvent => {
                if let Ok(event) = PenEvent::decode(&payload) {
                    if let Err(err) = injector.inject_pen(event, monitor) {
                        warn!(error = %err, "Windows Ink injection failed");
                    }
                    pen_count += 1;
                    let elapsed = pen_window_start.elapsed();
                    if elapsed >= Duration::from_millis(500) {
                        let pps = ((pen_count as f32) / elapsed.as_secs_f32()) as u32;
                        if let Ok(mut guard) = stats.lock() {
                            guard.pen_packets_per_sec = pps;
                            guard.last_pen = Some(event);
                        }
                        pen_count = 0;
                        pen_window_start = Instant::now();
                    }
                }
            }
            MessageType::ActionEvent => {
                if let Ok(action) = ActionEvent::decode(&payload) {
                    inject_action(action, squeeze_mapping, double_tap_mapping);
                }
            }
            MessageType::RequestIdr => {
                idr_requested.store(true, Ordering::Relaxed);
            }
            MessageType::Hello | MessageType::Ping | MessageType::Pong => {}
            MessageType::StreamConfig | MessageType::VideoFrame => {}
        }
    }

    injector.reset();
    session_alive.store(false, Ordering::Relaxed);
}
