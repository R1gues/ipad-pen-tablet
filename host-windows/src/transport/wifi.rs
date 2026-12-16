//! Wireless (Local Wi-Fi / LAN) TCP server, mDNS/Bonjour broadcaster, and pairing token store.

use std::fs;
use std::net::{IpAddr, Ipv4Addr, TcpListener, UdpSocket};
use std::path::PathBuf;

use mdns_sd::{ServiceDaemon, ServiceInfo};
use rand::Rng;
use tracing::warn;

/// Default TCP port for Wireless (Wi-Fi) streaming & input.
pub const DEFAULT_WIFI_PORT: u16 = 27351;
/// Bonjour / mDNS service type advertised on the local LAN.
pub const MDNS_SERVICE_TYPE: &str = "_ipadpentablet._tcp.local.";

/// Generates a random 6-digit numeric pairing PIN (e.g. `"482910"`).
#[must_use]
pub fn generate_pairing_pin() -> String {
    let mut rng = rand::thread_rng();
    let num: u32 = rng.gen_range(0..1_000_000);
    format!("{num:06}")
}

/// Best-effort detection of this PC's primary local IPv4 address for display in the UI.
#[must_use]
pub fn detect_local_ipv4() -> Option<Ipv4Addr> {
    let socket = UdpSocket::bind("0.0.0.0:0").ok()?;
    // Does not send packets; asks OS routing table which local interface reaches LAN/WAN.
    socket.connect("8.8.8.8:80").ok()?;
    match socket.local_addr().ok()?.ip() {
        IpAddr::V4(v4) if !v4.is_loopback() => Some(v4),
        _ => None,
    }
}

/// Active mDNS/Bonjour service advertisement handle. Unregisters automatically on drop.
pub struct MdnsAdvertiser {
    daemon: ServiceDaemon,
    fullname: String,
}

impl MdnsAdvertiser {
    /// Starts advertising `_ipadpentablet._tcp.local.` on `port`.
    pub fn start(port: u16) -> Option<Self> {
        let daemon = match ServiceDaemon::new() {
            Ok(d) => d,
            Err(err) => {
                warn!(error = %err, "Failed to start mDNS daemon");
                return None;
            }
        };

        let host_raw = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "WindowsPC".to_owned());
        let instance_name = host_raw.trim().to_owned();
        let host_fqdn = format!("{instance_name}.local.");
        let ip_str = detect_local_ipv4()
            .map(|ip| ip.to_string())
            .unwrap_or_default();

        let service_info = match ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            &instance_name,
            &host_fqdn,
            ip_str.as_str(),
            port,
            &[("ver", "1")][..],
        ) {
            Ok(info) => info.enable_addr_auto(),
            Err(err) => {
                warn!(error = %err, "Failed to construct mDNS ServiceInfo");
                return None;
            }
        };

        let fullname = service_info.get_fullname().to_owned();
        if let Err(err) = daemon.register(service_info) {
            warn!(error = %err, "Failed to register mDNS service");
            return None;
        }

        Some(Self { daemon, fullname })
    }
}

impl Drop for MdnsAdvertiser {
    fn drop(&mut self) {
        let _ = self.daemon.unregister(&self.fullname);
        let _ = self.daemon.shutdown();
    }
}

/// Binds a non-blocking TCP listener on `0.0.0.0:port` for incoming iPad Wi-Fi connections.
pub fn bind_wifi_listener(port: u16) -> std::io::Result<TcpListener> {
    let listener = TcpListener::bind((Ipv4Addr::UNSPECIFIED, port))?;
    listener.set_nonblocking(true)?;
    Ok(listener)
}

/// Loads remembered 32-byte pairing tokens from `%APPDATA%\ipad-pen-tablet\paired_tokens.txt`.
#[must_use]
pub fn load_paired_tokens() -> Vec<[u8; 32]> {
    let Some(path) = paired_tokens_path() else {
        return Vec::new();
    };
    let Ok(contents) = fs::read_to_string(path) else {
        return Vec::new();
    };
    contents
        .lines()
        .filter_map(|line| decode_hex_32(line.trim()))
        .collect()
}

/// Appends a newly issued 32-byte pairing token to disk.
pub fn save_paired_token(token: &[u8; 32]) {
    let Some(path) = paired_tokens_path() else {
        return;
    };
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let mut existing = load_paired_tokens();
    if !existing.contains(token) {
        existing.push(*token);
    }
    let body: String = existing
        .iter()
        .map(encode_hex_32)
        .collect::<Vec<_>>()
        .join("\n");
    let _ = fs::write(path, body);
}

/// Deletes all saved pairing tokens (forces any iPad to re-enter the 6-digit PIN).
pub fn clear_paired_tokens() {
    if let Some(path) = paired_tokens_path() {
        let _ = fs::remove_file(path);
    }
}

fn paired_tokens_path() -> Option<PathBuf> {
    let appdata = std::env::var_os("APPDATA")?;
    Some(
        PathBuf::from(appdata)
            .join("ipad-pen-tablet")
            .join("paired_tokens.txt"),
    )
}

fn encode_hex_32(bytes: &[u8; 32]) -> String {
    let mut out = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn decode_hex_32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (idx, chunk) in s.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let pair = std::str::from_utf8(chunk).ok()?;
        out[idx] = u8::from_str_radix(pair, 16).ok()?;
    }
    Some(out)
}
