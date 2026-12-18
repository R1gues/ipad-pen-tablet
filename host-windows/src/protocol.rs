//! Binary wire protocol framing matching `protocol/SPEC.md`.

use std::io::{self, Read, Write};
use thiserror::Error;

/// Fixed 2-byte frame magic (`"PT"` in little-endian).
pub const FRAME_MAGIC: u16 = 0x5054;
/// Current protocol version.
pub const PROTOCOL_VERSION: u8 = 1;
/// Fixed header size in bytes.
pub const HEADER_SIZE: usize = 8;
/// Fixed `HelloPayload` size in bytes.
pub const HELLO_SIZE: usize = 12;
/// Fixed `StreamConfig` size in bytes.
pub const STREAM_CONFIG_SIZE: usize = 12;
/// Fixed `VideoFrameHeader` size in bytes.
pub const VIDEO_FRAME_HEADER_SIZE: usize = 16;
/// Fixed `PenEvent` payload size in bytes.
pub const PEN_EVENT_SIZE: usize = 24;
/// Fixed `ActionEvent` payload size in bytes.
pub const ACTION_EVENT_SIZE: usize = 8;
/// Fixed `MouseEvent` payload size in bytes.
pub const MOUSE_EVENT_SIZE: usize = 12;
/// Maximum allowed wire payload size (8 MiB) to guard against malformed frames.
pub const MAX_PAYLOAD_LEN: usize = 8 * 1024 * 1024;
/// Default iPad TCP port tunneled over USB-C `usbmuxd`.
pub const DEFAULT_USB_PORT: u16 = 27350;

/// Errors returned while encoding or decoding wire frames.
#[derive(Debug, Error)]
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

    /// Action kind discriminant is not recognized.
    #[error("unknown action kind: 0x{0:02X}")]
    UnknownActionKind(u8),

    /// Mouse event kind discriminant is not recognized.
    #[error("unknown mouse kind: 0x{0:02X}")]
    UnknownMouseKind(u8),

    /// Payload length exceeds [`MAX_PAYLOAD_LEN`].
    #[error("payload length {0} exceeds maximum allowed ({MAX_PAYLOAD_LEN})")]
    PayloadTooLarge(u32),

    /// Underlying I/O error on stream read/write.
    #[error("stream I/O error: {0}")]
    Io(#[from] io::Error),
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
    MouseEvent = 0x22,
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
            0x22 => Ok(Self::MouseEvent),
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
        if payload_len as usize > MAX_PAYLOAD_LEN {
            return Err(ProtocolError::PayloadTooLarge(payload_len));
        }

        Ok(Self {
            msg_type,
            payload_len,
        })
    }
}

/// Capabilities handshake payload (`HELLO`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HelloPayload {
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub codecs: u16,
}

impl HelloPayload {
    pub const CODEC_H264: u16 = 1 << 0;
    pub const CODEC_HEVC: u16 = 1 << 1;

    #[must_use]
    pub fn encode(self) -> [u8; HELLO_SIZE] {
        let mut buf = [0u8; HELLO_SIZE];
        buf[0..2].copy_from_slice(&self.width.to_le_bytes());
        buf[2..4].copy_from_slice(&self.height.to_le_bytes());
        buf[4..6].copy_from_slice(&self.fps.to_le_bytes());
        buf[6..8].copy_from_slice(&self.codecs.to_le_bytes());
        buf
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < HELLO_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: HELLO_SIZE,
                actual: buf.len(),
            });
        }
        Ok(Self {
            width: u16::from_le_bytes([buf[0], buf[1]]),
            height: u16::from_le_bytes([buf[2], buf[3]]),
            fps: u16::from_le_bytes([buf[4], buf[5]]),
            codecs: u16::from_le_bytes([buf[6], buf[7]]),
        })
    }
}

/// Stream configuration sent from host to iPad (`STREAM_CONFIG`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StreamConfig {
    pub width: u16,
    pub height: u16,
    pub fps: u16,
    pub codec: u8,
    pub bitrate_kbps: u32,
}

impl StreamConfig {
    pub const CODEC_H264: u8 = 1;

    #[must_use]
    pub fn encode(self) -> [u8; STREAM_CONFIG_SIZE] {
        let mut buf = [0u8; STREAM_CONFIG_SIZE];
        buf[0..2].copy_from_slice(&self.width.to_le_bytes());
        buf[2..4].copy_from_slice(&self.height.to_le_bytes());
        buf[4..6].copy_from_slice(&self.fps.to_le_bytes());
        buf[6] = self.codec;
        buf[7] = 0;
        buf[8..12].copy_from_slice(&self.bitrate_kbps.to_le_bytes());
        buf
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < STREAM_CONFIG_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: STREAM_CONFIG_SIZE,
                actual: buf.len(),
            });
        }
        Ok(Self {
            width: u16::from_le_bytes([buf[0], buf[1]]),
            height: u16::from_le_bytes([buf[2], buf[3]]),
            fps: u16::from_le_bytes([buf[4], buf[5]]),
            codec: buf[6],
            bitrate_kbps: u32::from_le_bytes([buf[8], buf[9], buf[10], buf[11]]),
        })
    }
}

/// Fixed 16-byte header preceding Annex-B bitstream bytes in `VIDEO_FRAME`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoFrameHeader {
    pub frame_id: u32,
    pub pts_us: u64,
    pub flags: u32,
}

impl VideoFrameHeader {
    pub const FLAG_KEYFRAME: u32 = 1 << 0;

    #[must_use]
    pub fn encode(self) -> [u8; VIDEO_FRAME_HEADER_SIZE] {
        let mut buf = [0u8; VIDEO_FRAME_HEADER_SIZE];
        buf[0..4].copy_from_slice(&self.frame_id.to_le_bytes());
        buf[4..12].copy_from_slice(&self.pts_us.to_le_bytes());
        buf[12..16].copy_from_slice(&self.flags.to_le_bytes());
        buf
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < VIDEO_FRAME_HEADER_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: VIDEO_FRAME_HEADER_SIZE,
                actual: buf.len(),
            });
        }
        Ok(Self {
            frame_id: u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]),
            pts_us: u64::from_le_bytes([
                buf[4], buf[5], buf[6], buf[7], buf[8], buf[9], buf[10], buf[11],
            ]),
            flags: u32::from_le_bytes([buf[12], buf[13], buf[14], buf[15]]),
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

/// Action type discriminant for `ACTION_EVENT`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum ActionKind {
    Squeeze = 1,
    DoubleTap = 2,
    KeyDown = 3,
    KeyUp = 4,
    KeyTap = 5,
    RightClick = 6,
    Undo = 7,
    Redo = 8,
    UnicodeChar = 9,
}

impl TryFrom<u8> for ActionKind {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            1 => Ok(Self::Squeeze),
            2 => Ok(Self::DoubleTap),
            3 => Ok(Self::KeyDown),
            4 => Ok(Self::KeyUp),
            5 => Ok(Self::KeyTap),
            6 => Ok(Self::RightClick),
            7 => Ok(Self::Undo),
            8 => Ok(Self::Redo),
            9 => Ok(Self::UnicodeChar),
            other => Err(ProtocolError::UnknownActionKind(other)),
        }
    }
}

/// Shortcut / Pencil Pro gesture payload (`ACTION_EVENT`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ActionEvent {
    pub kind: ActionKind,
    pub modifiers: u8,
    pub vk_code: u16,
}

impl ActionEvent {
    pub const MOD_CTRL: u8 = 1 << 0;
    pub const MOD_SHIFT: u8 = 1 << 1;
    pub const MOD_ALT: u8 = 1 << 2;

    #[must_use]
    pub fn encode(self) -> [u8; ACTION_EVENT_SIZE] {
        let mut buf = [0u8; ACTION_EVENT_SIZE];
        buf[0] = self.kind as u8;
        buf[1] = self.modifiers;
        buf[2..4].copy_from_slice(&self.vk_code.to_le_bytes());
        buf
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < ACTION_EVENT_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: ACTION_EVENT_SIZE,
                actual: buf.len(),
            });
        }
        Ok(Self {
            kind: ActionKind::try_from(buf[0])?,
            modifiers: buf[1],
            vk_code: u16::from_le_bytes([buf[2], buf[3]]),
        })
    }
}

/// Mouse action discriminant for `MOUSE_EVENT`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum MouseKind {
    Move = 1,
    LeftDown = 2,
    LeftUp = 3,
    RightClick = 4,
    Wheel = 5,
}

impl TryFrom<u8> for MouseKind {
    type Error = ProtocolError;

    fn try_from(value: u8) -> Result<Self, Self::Error> {
        match value {
            1 => Ok(Self::Move),
            2 => Ok(Self::LeftDown),
            3 => Ok(Self::LeftUp),
            4 => Ok(Self::RightClick),
            5 => Ok(Self::Wheel),
            other => Err(ProtocolError::UnknownMouseKind(other)),
        }
    }
}

/// Touch-as-mouse / scroll payload (`MOUSE_EVENT`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MouseEvent {
    pub kind: MouseKind,
    pub x_norm: u16,
    pub y_norm: u16,
    pub wheel_delta: i16,
}

impl MouseEvent {
    #[must_use]
    pub fn encode(self) -> [u8; MOUSE_EVENT_SIZE] {
        let mut buf = [0u8; MOUSE_EVENT_SIZE];
        buf[0] = self.kind as u8;
        buf[1] = 0;
        buf[2..4].copy_from_slice(&self.x_norm.to_le_bytes());
        buf[4..6].copy_from_slice(&self.y_norm.to_le_bytes());
        buf[6..8].copy_from_slice(&self.wheel_delta.to_le_bytes());
        buf
    }

    pub fn decode(buf: &[u8]) -> Result<Self, ProtocolError> {
        if buf.len() < MOUSE_EVENT_SIZE {
            return Err(ProtocolError::BufferTooShort {
                expected: MOUSE_EVENT_SIZE,
                actual: buf.len(),
            });
        }
        Ok(Self {
            kind: MouseKind::try_from(buf[0])?,
            x_norm: u16::from_le_bytes([buf[2], buf[3]]),
            y_norm: u16::from_le_bytes([buf[4], buf[5]]),
            wheel_delta: i16::from_le_bytes([buf[6], buf[7]]),
        })
    }
}

/// Writes a framed message (`FrameHeader` + payload) to a stream.
pub fn write_frame<W: Write>(
    writer: &mut W,
    msg_type: MessageType,
    payload: &[u8],
) -> Result<(), ProtocolError> {
    let header = FrameHeader {
        msg_type,
        payload_len: payload.len() as u32,
    }
    .encode();
    writer.write_all(&header)?;
    if !payload.is_empty() {
        writer.write_all(payload)?;
    }
    Ok(())
}

/// Writes a framed `VIDEO_FRAME` without copying the bitstream into an intermediate `Vec`.
pub fn write_video_frame<W: Write>(
    writer: &mut W,
    video_header: VideoFrameHeader,
    bitstream: &[u8],
) -> Result<(), ProtocolError> {
    let payload_len = (VIDEO_FRAME_HEADER_SIZE + bitstream.len()) as u32;
    let frame_header = FrameHeader {
        msg_type: MessageType::VideoFrame,
        payload_len,
    }
    .encode();
    writer.write_all(&frame_header)?;
    writer.write_all(&video_header.encode())?;
    writer.write_all(bitstream)?;
    Ok(())
}

/// Reads a single framed message from a stream into a reusable buffer.
pub fn read_frame<R: Read>(
    reader: &mut R,
    payload_buf: &mut Vec<u8>,
) -> Result<FrameHeader, ProtocolError> {
    let mut header_bytes = [0u8; HEADER_SIZE];
    reader.read_exact(&mut header_bytes)?;
    let header = FrameHeader::decode(&header_bytes)?;
    payload_buf.resize(header.payload_len as usize, 0);
    if !payload_buf.is_empty() {
        reader.read_exact(payload_buf)?;
    }
    Ok(header)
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
        let decoded = FrameHeader::decode(&encoded).ok();
        assert_eq!(decoded, Some(original));
    }

    #[test]
    fn frame_header_should_reject_short_buffer() {
        let err = FrameHeader::decode(&[0x54, 0x50]);
        assert!(matches!(
            err,
            Err(ProtocolError::BufferTooShort {
                expected: HEADER_SIZE,
                actual: 2
            })
        ));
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
        let decoded = PenEvent::decode(&encoded).ok();
        assert_eq!(decoded, Some(original));
    }

    #[test]
    fn pen_event_should_reject_short_buffer() {
        let err = PenEvent::decode(&[0u8; 10]);
        assert!(matches!(
            err,
            Err(ProtocolError::BufferTooShort {
                expected: PEN_EVENT_SIZE,
                actual: 10
            })
        ));
    }

    #[test]
    fn action_event_should_roundtrip() {
        let original = ActionEvent {
            kind: ActionKind::KeyDown,
            modifiers: ActionEvent::MOD_CTRL | ActionEvent::MOD_SHIFT,
            vk_code: 0x5A,
        };
        let encoded = original.encode();
        let decoded = ActionEvent::decode(&encoded).ok();
        assert_eq!(decoded, Some(original));
    }

    #[test]
    fn unicode_char_action_should_roundtrip() {
        let original = ActionEvent {
            kind: ActionKind::UnicodeChar,
            modifiers: 0,
            vk_code: 'ç' as u16,
        };
        let encoded = original.encode();
        let decoded = ActionEvent::decode(&encoded).ok();
        assert_eq!(decoded, Some(original));
    }

    #[test]
    fn mouse_event_should_roundtrip() {
        let original = MouseEvent {
            kind: MouseKind::Wheel,
            x_norm: 32_768,
            y_norm: 16_384,
            wheel_delta: -120,
        };
        let encoded = original.encode();
        let decoded = MouseEvent::decode(&encoded).ok();
        assert_eq!(decoded, Some(original));
    }

    #[test]
    fn stream_config_should_roundtrip() {
        let original = StreamConfig {
            width: 1920,
            height: 1080,
            fps: 60,
            codec: StreamConfig::CODEC_H264,
            bitrate_kbps: 25_000,
        };
        let encoded = original.encode();
        let decoded = StreamConfig::decode(&encoded).ok();
        assert_eq!(decoded, Some(original));
    }

    #[test]
    fn write_and_read_frame_should_roundtrip() {
        let mut wire = Vec::new();
        let event = PenEvent {
            seq: 7,
            timestamp_us: 99,
            flags: PenEvent::FLAG_IN_RANGE,
            x_norm: 1000,
            y_norm: 2000,
            pressure: 512,
            tilt_x: 10,
            tilt_y: -15,
            twist: 90,
        };
        let write_res = write_frame(&mut wire, MessageType::PenEvent, &event.encode());
        assert!(write_res.is_ok());

        let mut cursor = io::Cursor::new(wire);
        let mut payload = Vec::new();
        let header = read_frame(&mut cursor, &mut payload).ok();
        assert_eq!(
            header,
            Some(FrameHeader {
                msg_type: MessageType::PenEvent,
                payload_len: PEN_EVENT_SIZE as u32,
            })
        );
        assert_eq!(PenEvent::decode(&payload).ok(), Some(event));
    }
}
