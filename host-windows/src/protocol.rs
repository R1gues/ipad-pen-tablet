//! Binary wire protocol framing matching `protocol/SPEC.md`.

use thiserror::Error;

/// Fixed 2-byte frame magic (`"PT"` in little-endian).
pub const FRAME_MAGIC: u16 = 0x5054;
/// Current protocol version.
pub const PROTOCOL_VERSION: u8 = 1;
/// Fixed header size in bytes.
pub const HEADER_SIZE: usize = 8;
/// Fixed `PenEvent` payload size in bytes.
pub const PEN_EVENT_SIZE: usize = 24;

/// Errors returned while decoding wire frames or payloads.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum ProtocolError {
    /// Input buffer did not contain enough bytes.
    #[error("buffer too short: expected at least {expected} bytes, got {actual}")]
    BufferTooShort { expected: usize, actual: usize },

    /// Frame magic bytes did not match [`FRAME_MAGIC`].
    #[error("invalid frame magic: 0x{0:04X}")]
    InvalidMagic(u16),

    /// Protocol version is not supported by this host.
    #[error("unsupported protocol version: {0}")]
    UnsupportedVersion(u8),

    /// Message discriminant is not recognized.
    #[error("unknown message type: 0x{0:02X}")]
    UnknownMessageType(u8),
}

/// Wire message type discriminant.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum MessageType {
    Hello = 0x01,
    Ping = 0x02,
    Pong = 0x03,
    StreamConfig = 0x10,
    VideoFrame = 0x11,
    RequestIdr = 0x12,
    PenEvent = 0x20,
    ActionEvent = 0x21,
}

impl TryFrom<u8> for MessageType {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            0x01 => Ok(Self::Hello),
            0x02 => Ok(Self::Ping),
            0x03 => Ok(Self::Pong),
            0x10 => Ok(Self::StreamConfig),
            0x11 => Ok(Self::VideoFrame),
            0x12 => Ok(Self::RequestIdr),
            0x20 => Ok(Self::PenEvent),
            0x21 => Ok(Self::ActionEvent),
            other => Err(ProtocolError::UnknownMessageType(other)),
        }
    }
}

/// Fixed 8-byte wire frame header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHeader {
    pub msg_type: MessageType,
    pub payload_len: u32,
}

impl FrameHeader {
    /// Serializes the header into an 8-byte little-endian array.
    #[must_use]
    pub fn encode(self) -> [u8; HEADER_SIZE] {
        let mut buf = [0u8; HEADER_SIZE];
        buf[0..2].copy_from_slice(&FRAME_MAGIC.to_le_bytes());
        buf[2] = PROTOCOL_VERSION;
        buf[3] = self.msg_type as u8;
        buf[4..8].copy_from_slice(&self.payload_len.to_le_bytes());
        buf
    }

    /// Decodes a header from a byte slice of at least [`HEADER_SIZE`] bytes.
    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < HEADER_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: HEADER_SIZE,
                actual: buf.len(),
            });
        }

        let magic = u16::from_le_bytes([buf[0], buf[1]]);
        if magic != FRAME_MAGIC {
            return Err(ProtocolError::InvalidMagic(magic));
        }

        let version = buf[2];
        if version != PROTOCOL_VERSION {
            return Err(ProtocolError::UnsupportedVersion(version));
        }

        let msg_type = MessageType::try_from(buf[3])?;
        let payload_len = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]);

        Ok(Self {
            msg_type,
            payload_len,
        })
    }
}

/// Apple Pencil Pro telemetry payload (`PEN_EVENT`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PenEvent {
    pub seq: u32,
    pub timestamp_us: u64,
    pub flags: u16,
    pub x_norm: u16,
    pub y_norm: u16,
    pub pressure: u16,
    pub tilt_x: i8,
    pub tilt_y: i8,
    pub twist: u16,
}

impl PenEvent {
    /// Pen is hovering in range of the screen.
    pub const FLAG_IN_RANGE: u16 = 1 << 0;
    /// Pen tip is touching the screen.
    pub const FLAG_IN_CONTACT: u16 = 1 << 1;
    /// Barrel button is pressed.
    pub const FLAG_BARREL: u16 = 1 << 2;
    /// Eraser mode is active.
    pub const FLAG_ERASER: u16 = 1 << 3;
    /// Pen is inverted.
    pub const FLAG_INVERTED: u16 = 1 << 4;

    /// Serializes the pen event into a 24-byte little-endian array.
    #[must_use]
    pub fn encode(self) -> [u8; PEN_EVENT_SIZE] {
        let mut buf = [0u8; PEN_EVENT_SIZE];
        buf[0..4].copy_from_slice(&self.seq.to_le_bytes());
        buf[4..12].copy_from_slice(&self.timestamp_us.to_le_bytes());
        buf[12..14].copy_from_slice(&self.flags.to_le_bytes());
        buf[14..16].copy_from_slice(&self.x_norm.to_le_bytes());
        buf[16..18].copy_from_slice(&self.y_norm.to_le_bytes());
        buf[18..20].copy_from_slice(&self.pressure.to_le_bytes());
        buf[20] = self.tilt_x as u8;
        buf[21] = self.tilt_y as u8;
        buf[22..24].copy_from_slice(&self.twist.to_le_bytes());
        buf
    }

    /// Decodes a pen event from a byte slice of at least [`PEN_EVENT_SIZE`] bytes.
    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < PEN_EVENT_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: PEN_EVENT_SIZE,
                actual: buf.len(),
            });
        }

        Ok(Self {
            seq: u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]),
            timestamp_us: u64::from_le_bytes([
                buf[4], buf[5], buf[6], buf[7], buf[8], buf[9], buf[10], buf[11],
            ]),
            flags: u16::from_le_bytes([buf[12], buf[13]]),
            x_norm: u16::from_le_bytes([buf[14], buf[15]]),
            y_norm: u16::from_le_bytes([buf[16], buf[17]]),
            pressure: u16::from_le_bytes([buf[18], buf[19]]),
            tilt_x: buf[20] as i8,
            tilt_y: buf[21] as i8,
            twist: u16::from_le_bytes([buf[22], buf[23]]),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_header_should_roundtrip() {
        let original = FrameHeader {
            msg_type: MessageType::PenEvent,
            payload_len: PEN_EVENT_SIZE as u32,
        };
        let encoded = original.encode();
        let decoded = FrameHeader::decode(&encoded);
        assert_eq!(decoded, Ok(original));
    }

    #[test]
    fn frame_header_should_reject_short_buffer() {
        let err = FrameHeader::decode(&[0x54, 0x50]);
        assert_eq!(
            err,
            Err(ProtocolError::BufferTooShort {
                expected: HEADER_SIZE,
                actual: 2,
            })
        );
    }

    #[test]
    fn frame_header_should_reject_invalid_magic() {
        let mut bytes = FrameHeader {
            msg_type: MessageType::Ping,
            payload_len: 8,
        }
        .encode();
        bytes[0] = 0xFF;
        assert!(matches!(
            FrameHeader::decode(&bytes),
            Err(ProtocolError::InvalidMagic(_))
        ));
    }

    #[test]
    fn pen_event_should_roundtrip() {
        let original = PenEvent {
            seq: 42,
            timestamp_us: 1_234_567_890,
            flags: PenEvent::FLAG_IN_RANGE | PenEvent::FLAG_IN_CONTACT,
            x_norm: 32_768,
            y_norm: 16_384,
            pressure: 768,
            tilt_x: -25,
            tilt_y: 40,
            twist: 270,
        };
        let encoded = original.encode();
        let decoded = PenEvent::decode(&encoded);
        assert_eq!(decoded, Ok(original));
    }

    #[test]
    fn pen_event_should_reject_short_buffer() {
        let err = PenEvent::decode(&[0u8; 10]);
        assert_eq!(
            err,
            Err(ProtocolError::BufferTooShort {
                expected: PEN_EVENT_SIZE,
                actual: 10,
            })
        );
    }
}
