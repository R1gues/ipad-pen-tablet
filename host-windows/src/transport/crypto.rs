//! X25519 + PIN/token HMAC handshake and ChaCha20-Poly1305 frame encryption for Wireless (Wi-Fi).

use std::io::{self, Read, Write};

use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::Sha256;
use thiserror::Error;
use x25519_dalek::{EphemeralSecret, PublicKey};

use crate::protocol::{
    FrameHeader, MessageType, ProtocolError, VideoFrameHeader, HEADER_SIZE, MAX_PAYLOAD_LEN,
    VIDEO_FRAME_HEADER_SIZE,
};

type HmacSha256 = Hmac<Sha256>;

/// Wire magic for the Wireless v1 handshake.
pub const WIFI_HANDSHAKE_MAGIC: [u8; 4] = *b"PTW1";
/// Auth mode: 6-digit pairing PIN.
pub const AUTH_MODE_PIN: u8 = 0x01;
/// Auth mode: previously issued 32-byte pairing token.
pub const AUTH_MODE_TOKEN: u8 = 0x02;

/// ServerAuthOk status bytes.
pub const AUTH_STATUS_REJECTED: u8 = 0x00;
pub const AUTH_STATUS_OK_NEW_TOKEN: u8 = 0x01;
pub const AUTH_STATUS_OK_REMEMBERED: u8 = 0x02;

const MAX_ENCRYPTED_RECORD: usize = HEADER_SIZE + MAX_PAYLOAD_LEN + 16;

/// Errors returned by the Wireless crypto handshake or encrypted framing layer.
#[derive(Debug, Error)]
pub enum CryptoError {
    #[error("invalid handshake magic")]
    InvalidMagic,

    #[error("authentication failed (wrong PIN or unrecognized token)")]
    AuthFailed,

    #[error("AEAD encryption/decryption failed")]
    AeadFailed,

    #[error("encrypted record length {0} is invalid")]
    InvalidRecordLength(usize),

    #[error("I/O error: {0}")]
    Io(#[from] io::Error),

    #[error("protocol error: {0}")]
    Protocol(#[from] ProtocolError),
}

/// Pair of directional ChaCha20-Poly1305 session keys derived from X25519 + HKDF-SHA256.
#[derive(Clone)]
pub struct SessionKeys {
    pub host_to_ipad: [u8; 32],
    pub ipad_to_host: [u8; 32],
}

/// Result of a completed server-side Wireless handshake.
pub struct ServerHandshakeResult {
    pub keys: SessionKeys,
    /// Newly generated 32-byte pairing token if the client authenticated via PIN.
    pub new_pairing_token: Option<[u8; 32]>,
}

/// Runs the host-side Wireless handshake over `stream`.
pub fn server_handshake<S: Read + Write>(
    stream: &mut S,
    active_pin: &str,
    paired_tokens: &[[u8; 32]],
) -> Result<ServerHandshakeResult, CryptoError> {
    let server_secret = EphemeralSecret::random_from_rng(OsRng);
    let server_pub = PublicKey::from(&server_secret);
    let mut server_nonce = [0u8; 12];
    OsRng.fill_bytes(&mut server_nonce);

    // 1. Send ServerHello (48 bytes)
    let mut server_hello = [0u8; 48];
    server_hello[0..4].copy_from_slice(&WIFI_HANDSHAKE_MAGIC);
    server_hello[4..36].copy_from_slice(server_pub.as_bytes());
    server_hello[36..48].copy_from_slice(&server_nonce);
    stream.write_all(&server_hello)?;
    stream.flush()?;

    // 2. Read ClientAuth (81 bytes)
    let mut client_auth = [0u8; 81];
    stream.read_exact(&mut client_auth)?;
    if client_auth[0..4] != WIFI_HANDSHAKE_MAGIC {
        return Err(CryptoError::InvalidMagic);
    }

    let mut client_pub_bytes = [0u8; 32];
    client_pub_bytes.copy_from_slice(&client_auth[4..36]);
    let auth_mode = client_auth[36];
    let mut client_nonce = [0u8; 12];
    client_nonce.copy_from_slice(&client_auth[37..49]);
    let client_mac = &client_auth[49..81];

    // 3. Verify HMAC against PIN or remembered pairing tokens
    let auth_ok = match auth_mode {
        AUTH_MODE_PIN => verify_auth_mac(
            active_pin.as_bytes(),
            server_pub.as_bytes(),
            &client_pub_bytes,
            &server_nonce,
            &client_nonce,
            client_mac,
        ),
        AUTH_MODE_TOKEN => paired_tokens.iter().any(|token| {
            verify_auth_mac(
                token,
                server_pub.as_bytes(),
                &client_pub_bytes,
                &server_nonce,
                &client_nonce,
                client_mac,
            )
        }),
        _ => false,
    };

    if !auth_ok {
        let mut reject = [0u8; 5];
        reject[0..4].copy_from_slice(&WIFI_HANDSHAKE_MAGIC);
        reject[4] = AUTH_STATUS_REJECTED;
        let _ = stream.write_all(&reject);
        let _ = stream.flush();
        return Err(CryptoError::AuthFailed);
    }

    let client_pub = PublicKey::from(client_pub_bytes);
    let shared = server_secret.diffie_hellman(&client_pub);
    let keys = derive_session_keys(shared.as_bytes(), &server_nonce, &client_nonce)?;

    if auth_mode == AUTH_MODE_PIN {
        let mut token = [0u8; 32];
        OsRng.fill_bytes(&mut token);
        let cipher = ChaCha20Poly1305::new(Key::from_slice(&keys.host_to_ipad));
        let nonce = counter_nonce(0);
        let sealed = cipher
            .encrypt(&nonce, token.as_slice())
            .map_err(|_| CryptoError::AeadFailed)?;

        let mut resp = [0u8; 53];
        resp[0..4].copy_from_slice(&WIFI_HANDSHAKE_MAGIC);
        resp[4] = AUTH_STATUS_OK_NEW_TOKEN;
        resp[5..53].copy_from_slice(&sealed);
        stream.write_all(&resp)?;
        stream.flush()?;

        Ok(ServerHandshakeResult {
            keys,
            new_pairing_token: Some(token),
        })
    } else {
        let mut resp = [0u8; 5];
        resp[0..4].copy_from_slice(&WIFI_HANDSHAKE_MAGIC);
        resp[4] = AUTH_STATUS_OK_REMEMBERED;
        stream.write_all(&resp)?;
        stream.flush()?;

        Ok(ServerHandshakeResult {
            keys,
            new_pairing_token: None,
        })
    }
}

/// Encrypted ChaCha20-Poly1305 frame writer (Host -> iPad direction).
pub struct EncryptedFrameWriter<W: Write> {
    inner: W,
    cipher: ChaCha20Poly1305,
    counter: u64,
    scratch: Vec<u8>,
}

impl<W: Write> EncryptedFrameWriter<W> {
    pub fn new(inner: W, key: &[u8; 32]) -> Self {
        Self {
            inner,
            cipher: ChaCha20Poly1305::new(Key::from_slice(key)),
            counter: 1,
            scratch: Vec::with_capacity(64 * 1024),
        }
    }

    pub fn write_frame(
        &mut self,
        msg_type: MessageType,
        payload: &[u8],
    ) -> Result<(), CryptoError> {
        let header = FrameHeader {
            msg_type,
            payload_len: payload.len() as u32,
        }
        .encode();
        self.scratch.clear();
        self.scratch.extend_from_slice(&header);
        self.scratch.extend_from_slice(payload);
        self.write_encrypted_scratch()
    }

    pub fn write_video_frame(
        &mut self,
        video_header: VideoFrameHeader,
        bitstream: &[u8],
    ) -> Result<(), CryptoError> {
        let payload_len = (VIDEO_FRAME_HEADER_SIZE + bitstream.len()) as u32;
        let header = FrameHeader {
            msg_type: MessageType::VideoFrame,
            payload_len,
        }
        .encode();
        self.scratch.clear();
        self.scratch.reserve(HEADER_SIZE + payload_len as usize);
        self.scratch.extend_from_slice(&header);
        self.scratch.extend_from_slice(&video_header.encode());
        self.scratch.extend_from_slice(bitstream);
        self.write_encrypted_scratch()
    }

    pub fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }

    fn write_encrypted_scratch(&mut self) -> Result<(), CryptoError> {
        let nonce = counter_nonce(self.counter);
        self.counter = self.counter.wrapping_add(1);
        let sealed = self
            .cipher
            .encrypt(&nonce, self.scratch.as_slice())
            .map_err(|_| CryptoError::AeadFailed)?;
        let len_le = (sealed.len() as u32).to_le_bytes();
        self.inner.write_all(&len_le)?;
        self.inner.write_all(&sealed)?;
        Ok(())
    }
}

/// Encrypted ChaCha20-Poly1305 frame reader (iPad -> Host direction).
pub struct EncryptedFrameReader<R: Read> {
    inner: R,
    cipher: ChaCha20Poly1305,
    counter: u64,
    cipher_buf: Vec<u8>,
}

impl<R: Read> EncryptedFrameReader<R> {
    pub fn new(inner: R, key: &[u8; 32]) -> Self {
        Self {
            inner,
            cipher: ChaCha20Poly1305::new(Key::from_slice(key)),
            counter: 1,
            cipher_buf: Vec::with_capacity(256),
        }
    }

    pub fn read_frame(&mut self, payload_buf: &mut Vec<u8>) -> Result<FrameHeader, CryptoError> {
        let mut len_bytes = [0u8; 4];
        self.inner.read_exact(&mut len_bytes)?;
        let rec_len = u32::from_le_bytes(len_bytes) as usize;
        if !(HEADER_SIZE + 16..=MAX_ENCRYPTED_RECORD).contains(&rec_len) {
            return Err(CryptoError::InvalidRecordLength(rec_len));
        }

        self.cipher_buf.resize(rec_len, 0);
        self.inner.read_exact(&mut self.cipher_buf)?;

        let nonce = counter_nonce(self.counter);
        self.counter = self.counter.wrapping_add(1);

        let plaintext = self
            .cipher
            .decrypt(&nonce, self.cipher_buf.as_slice())
            .map_err(|_| CryptoError::AeadFailed)?;

        let header = FrameHeader::decode(&plaintext)?;
        let expected_total = HEADER_SIZE + header.payload_len as usize;
        if plaintext.len() < expected_total {
            return Err(ProtocolError::BufferTooShort {
                expected: expected_total,
                actual: plaintext.len(),
            }
            .into());
        }

        payload_buf.clear();
        payload_buf.extend_from_slice(&plaintext[HEADER_SIZE..expected_total]);
        Ok(header)
    }
}

pub fn compute_auth_mac(
    secret: &[u8],
    server_pub: &[u8; 32],
    client_pub: &[u8; 32],
    server_nonce: &[u8; 12],
    client_nonce: &[u8; 12],
) -> Result<[u8; 32], CryptoError> {
    let mut mac =
        <HmacSha256 as Mac>::new_from_slice(secret).map_err(|_| CryptoError::AeadFailed)?;
    mac.update(b"PTW1-AUTH");
    mac.update(server_pub);
    mac.update(client_pub);
    mac.update(server_nonce);
    mac.update(client_nonce);
    let result = mac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&result);
    Ok(out)
}

fn verify_auth_mac(
    secret: &[u8],
    server_pub: &[u8; 32],
    client_pub: &[u8; 32],
    server_nonce: &[u8; 12],
    client_nonce: &[u8; 12],
    expected: &[u8],
) -> bool {
    let Ok(mut mac) = <HmacSha256 as Mac>::new_from_slice(secret) else {
        return false;
    };
    mac.update(b"PTW1-AUTH");
    mac.update(server_pub);
    mac.update(client_pub);
    mac.update(server_nonce);
    mac.update(client_nonce);
    mac.verify_slice(expected).is_ok()
}

pub fn derive_session_keys(
    shared_secret: &[u8],
    server_nonce: &[u8; 12],
    client_nonce: &[u8; 12],
) -> Result<SessionKeys, CryptoError> {
    let mut salt = [0u8; 24];
    salt[0..12].copy_from_slice(server_nonce);
    salt[12..24].copy_from_slice(client_nonce);

    let hk = Hkdf::<Sha256>::new(Some(&salt), shared_secret);
    let mut host_to_ipad = [0u8; 32];
    let mut ipad_to_host = [0u8; 32];
    hk.expand(b"PTW1-H2I", &mut host_to_ipad)
        .map_err(|_| CryptoError::AeadFailed)?;
    hk.expand(b"PTW1-I2H", &mut ipad_to_host)
        .map_err(|_| CryptoError::AeadFailed)?;

    Ok(SessionKeys {
        host_to_ipad,
        ipad_to_host,
    })
}

fn counter_nonce(counter: u64) -> Nonce {
    let mut bytes = [0u8; 12];
    bytes[4..12].copy_from_slice(&counter.to_le_bytes());
    *Nonce::from_slice(&bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::PenEvent;

    #[test]
    fn encrypted_frame_writer_and_reader_should_roundtrip() {
        let key = [0x42u8; 32];
        let mut wire = Vec::new();
        {
            let mut writer = EncryptedFrameWriter::new(&mut wire, &key);
            let pen = PenEvent {
                seq: 10,
                timestamp_us: 999,
                flags: PenEvent::FLAG_IN_RANGE | PenEvent::FLAG_IN_CONTACT,
                x_norm: 12345,
                y_norm: 54321,
                pressure: 800,
                tilt_x: 15,
                tilt_y: -20,
                twist: 45,
            };
            assert!(writer
                .write_frame(MessageType::PenEvent, &pen.encode())
                .is_ok());
        }

        let mut reader = EncryptedFrameReader::new(io::Cursor::new(wire), &key);
        let mut payload = Vec::new();
        let header = reader.read_frame(&mut payload).ok();
        assert_eq!(header.map(|h| h.msg_type), Some(MessageType::PenEvent));
        let decoded = PenEvent::decode(&payload).ok();
        assert_eq!(decoded.map(|p| p.pressure), Some(800));
    }
}
