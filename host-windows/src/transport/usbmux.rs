//! Apple `usbmuxd` USB-C TCP tunnel client (`127.0.0.1:27015`).

use std::io::{self, Cursor, Read, Write};
use std::net::TcpStream;
use std::time::Duration;

use plist::{Dictionary, Value};
use thiserror::Error;

const USBMUXD_ADDR: &str = "127.0.0.1:27015";
const USBMUX_HEADER_LEN: usize = 16;
const USBMUX_PROTOCOL_PLIST: u32 = 1;
const USBMUX_MSG_PLIST: u32 = 8;

/// Errors returned by the `usbmuxd` USB tunnel client.
#[derive(Debug, Error)]
pub enum UsbmuxError {
    #[error("failed to connect to Apple usbmuxd at {USBMUXD_ADDR} (is Apple Mobile Device Service running?): {0}")]
    DaemonUnavailable(io::Error),

    #[error("usbmuxd I/O error: {0}")]
    Io(#[from] io::Error),

    #[error("usbmuxd plist error: {0}")]
    Plist(#[from] plist::Error),

    #[error("unexpected usbmuxd response: {0}")]
    UnexpectedResponse(String),

    #[error("usbmuxd connect failed with error code {0} (3 = iPad app not listening yet)")]
    ConnectRejected(i64),
}

/// A USB-attached Apple device reported by `usbmuxd`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UsbDevice {
    pub device_id: i64,
    pub serial_number: String,
    pub connection_type: String,
}

/// Converts a host-order TCP port into the `htons` integer expected by `usbmuxd`'s plist `PortNumber`.
#[must_use]
pub fn usbmux_port_number(port: u16) -> u16 {
    port.to_be()
}

/// Queries `usbmuxd` for currently attached USB Apple devices.
pub fn list_usb_devices() -> Result<Vec<UsbDevice>, UsbmuxError> {
    let mut stream = TcpStream::connect(USBMUXD_ADDR).map_err(UsbmuxError::DaemonUnavailable)?;
    stream.set_read_timeout(Some(Duration::from_secs(2)))?;
    stream.set_write_timeout(Some(Duration::from_secs(2)))?;

    let mut req = Dictionary::new();
    req.insert("MessageType".into(), Value::String("ListDevices".into()));
    req.insert(
        "ClientVersionString".into(),
        Value::String("ipad-pen-host".into()),
    );
    req.insert("ProgName".into(), Value::String("ipad-pen-host".into()));

    send_plist_packet(&mut stream, 1, &Value::Dictionary(req))?;
    let resp = recv_plist_packet(&mut stream)?;

    let dict = resp
        .as_dictionary()
        .ok_or_else(|| UsbmuxError::UnexpectedResponse("response was not a dictionary".into()))?;

    let list = dict
        .get("DeviceList")
        .and_then(Value::as_array)
        .ok_or_else(|| UsbmuxError::UnexpectedResponse("missing DeviceList array".into()))?;

    let mut devices = Vec::new();
    for entry in list {
        let Some(entry_dict) = entry.as_dictionary() else {
            continue;
        };
        let Some(device_id) = entry_dict
            .get("DeviceID")
            .and_then(Value::as_signed_integer)
        else {
            continue;
        };
        let props = entry_dict.get("Properties").and_then(Value::as_dictionary);
        let connection_type = props
            .and_then(|p| p.get("ConnectionType"))
            .and_then(Value::as_string)
            .unwrap_or("Unknown")
            .to_owned();
        if connection_type != "USB" {
            continue;
        }
        let serial_number = props
            .and_then(|p| p.get("SerialNumber"))
            .and_then(Value::as_string)
            .unwrap_or("unknown")
            .to_owned();

        devices.push(UsbDevice {
            device_id,
            serial_number,
            connection_type,
        });
    }

    Ok(devices)
}

/// Opens a low-latency (`TCP_NODELAY`) USB tunnel to `port` on the specified iPad `device_id`.
pub fn connect_device_port(device_id: i64, port: u16) -> Result<TcpStream, UsbmuxError> {
    let mut stream = TcpStream::connect(USBMUXD_ADDR).map_err(UsbmuxError::DaemonUnavailable)?;
    stream.set_read_timeout(Some(Duration::from_secs(3)))?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;

    let mut req = Dictionary::new();
    req.insert("MessageType".into(), Value::String("Connect".into()));
    req.insert("DeviceID".into(), Value::Integer(device_id.into()));
    req.insert(
        "PortNumber".into(),
        Value::Integer(i64::from(usbmux_port_number(port)).into()),
    );
    req.insert(
        "ClientVersionString".into(),
        Value::String("ipad-pen-host".into()),
    );
    req.insert("ProgName".into(), Value::String("ipad-pen-host".into()));

    send_plist_packet(&mut stream, 2, &Value::Dictionary(req))?;
    let resp = recv_plist_packet(&mut stream)?;

    let number = resp
        .as_dictionary()
        .and_then(|d| d.get("Number"))
        .and_then(Value::as_signed_integer)
        .ok_or_else(|| UsbmuxError::UnexpectedResponse("missing Result Number".into()))?;

    if number != 0 {
        return Err(UsbmuxError::ConnectRejected(number));
    }

    // Switch to blocking, low-latency mode for streaming after handshake succeeds.
    stream.set_read_timeout(None)?;
    stream.set_write_timeout(Some(Duration::from_secs(2)))?;
    stream.set_nodelay(true)?;
    Ok(stream)
}

fn send_plist_packet<W: Write>(writer: &mut W, tag: u32, value: &Value) -> Result<(), UsbmuxError> {
    let mut xml_bytes = Vec::new();
    plist::to_writer_xml(&mut xml_bytes, value)?;

    let total_len = (USBMUX_HEADER_LEN + xml_bytes.len()) as u32;
    let mut header = [0u8; USBMUX_HEADER_LEN];
    header[0..4].copy_from_slice(&total_len.to_le_bytes());
    header[4..8].copy_from_slice(&USBMUX_PROTOCOL_PLIST.to_le_bytes());
    header[8..12].copy_from_slice(&USBMUX_MSG_PLIST.to_le_bytes());
    header[12..16].copy_from_slice(&tag.to_le_bytes());

    writer.write_all(&header)?;
    writer.write_all(&xml_bytes)?;
    writer.flush()?;
    Ok(())
}

fn recv_plist_packet<R: Read>(reader: &mut R) -> Result<Value, UsbmuxError> {
    let mut header = [0u8; USBMUX_HEADER_LEN];
    reader.read_exact(&mut header)?;

    let total_len = u32::from_le_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if !(USBMUX_HEADER_LEN..=1024 * 1024).contains(&total_len) {
        return Err(UsbmuxError::UnexpectedResponse(format!(
            "invalid packet length {total_len}"
        )));
    }

    let body_len = total_len - USBMUX_HEADER_LEN;
    let mut body = vec![0u8; body_len];
    reader.read_exact(&mut body)?;

    let value = plist::from_reader(Cursor::new(body))?;
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usbmux_port_number_should_swap_bytes_on_little_endian() {
        // 27350 = 0x6AD6 -> network byte order viewed as LE u16 is 0xD66A = 54890.
        if cfg!(target_endian = "little") {
            assert_eq!(usbmux_port_number(27350), 0xD66A);
        }
    }

    #[test]
    fn plist_packet_should_roundtrip() {
        let mut dict = Dictionary::new();
        dict.insert("MessageType".into(), Value::String("Result".into()));
        dict.insert("Number".into(), Value::Integer(0.into()));
        let value = Value::Dictionary(dict);

        let mut buf = Vec::new();
        let send_res = send_plist_packet(&mut buf, 9, &value);
        assert!(send_res.is_ok());

        let mut cursor = Cursor::new(buf);
        let decoded = recv_plist_packet(&mut cursor).ok();
        assert_eq!(decoded, Some(value));
    }
}
