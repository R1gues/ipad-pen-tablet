# Wire Protocol Specification (v1)

All multi-byte integers are **little-endian**.

## 1. Frame Header (8 bytes)

Every message on the control, video, and input channels starts with a fixed 8-byte header:

| Offset | Size | Type | Field | Description |
| :--- | :--- | :--- | :--- | :--- |
| 0 | 2 | `u16` | `magic` | `0x5054` (`"PT"` — Pen Tablet) |
| 2 | 1 | `u8` | `version` | Protocol version (`1`) |
| 3 | 1 | `u8` | `msg_type` | Message type discriminant |
| 4 | 4 | `u32` | `payload_len` | Payload byte length (excluding header) |

## 2. Message Types (`msg_type`)

| Value | Name | Direction | Purpose |
| :--- | :--- | :--- | :--- |
| `0x01` | `HELLO` | Both | Capabilities handshake (`width`, `height`, `fps`, `codecs`) |
| `0x02` | `PING` | Both | Latency probe (`timestamp_us: u64`) |
| `0x03` | `PONG` | Both | Latency echo (`timestamp_us: u64`) |
| `0x10` | `STREAM_CONFIG` | Host → iPad | Active monitor size, target fps, codec, bitrate |
| `0x11` | `VIDEO_FRAME` | Host → iPad | Encoded H.264/HEVC access unit (`frame_id`, `pts_us`, `flags`, Annex-B data) |
| `0x12` | `REQUEST_IDR` | iPad → Host | Request immediate keyframe (empty payload) |
| `0x20` | `PEN_EVENT` | iPad → Host | Apple Pencil Pro telemetry (24 bytes payload) |
| `0x21` | `ACTION_EVENT` | iPad → Host | Squeeze, double-tap, sidebar shortcut, or 2-finger gesture (8 bytes payload) |

## 3. Payload Layouts

### `HELLO` (12 bytes)
| Offset | Size | Type | Field |
| :--- | :--- | :--- | :--- |
| 0 | 2 | `u16` | `width` |
| 2 | 2 | `u16` | `height` |
| 4 | 2 | `u16` | `fps` |
| 6 | 2 | `u16` | `codecs` (Bit 0: H.264, Bit 1: HEVC) |
| 8 | 4 | `u32` | `reserved` (`0`) |

### `STREAM_CONFIG` (12 bytes)
| Offset | Size | Type | Field |
| :--- | :--- | :--- | :--- |
| 0 | 2 | `u16` | `width` |
| 2 | 2 | `u16` | `height` |
| 4 | 2 | `u16` | `fps` |
| 6 | 1 | `u8` | `codec` (`1` = H.264, `2` = HEVC) |
| 7 | 1 | `u8` | `reserved` (`0`) |
| 8 | 4 | `u32` | `bitrate_kbps` |

### `VIDEO_FRAME` (16-byte header + Annex-B bitstream)
| Offset | Size | Type | Field |
| :--- | :--- | :--- | :--- |
| 0 | 4 | `u32` | `frame_id` |
| 4 | 8 | `u64` | `pts_us` |
| 12 | 4 | `u32` | `flags` (Bit 0: `KEYFRAME`) |
| 16 | N | `[u8]` | Annex-B H.264/HEVC NAL units |

### `PEN_EVENT` (24 bytes)
| Offset | Size | Type | Field | Range / Notes |
| :--- | :--- | :--- | :--- | :--- |
| 0 | 4 | `u32` | `seq` | Monotonic sequence number |
| 4 | 8 | `u64` | `timestamp_us` | Monotonic iPad timestamp in microseconds |
| 12 | 2 | `u16` | `flags` | Bit 0: `IN_RANGE`, Bit 1: `IN_CONTACT`, Bit 2: `BARREL`, Bit 3: `ERASER`, Bit 4: `INVERTED` |
| 14 | 2 | `u16` | `x_norm` | Normalized X inside video rect (`0..=65535`) |
| 16 | 2 | `u16` | `y_norm` | Normalized Y inside video rect (`0..=65535`) |
| 18 | 2 | `u16` | `pressure` | Windows Ink pressure (`0..=1024`) |
| 20 | 1 | `i8` | `tilt_x` | Tilt X in degrees (`-90..=90`) |
| 21 | 1 | `i8` | `tilt_y` | Tilt Y in degrees (`-90..=90`) |
| 22 | 2 | `u16` | `twist` | Barrel roll angle in degrees (`0..=359`) |

### `ACTION_EVENT` (8 bytes)
| Offset | Size | Type | Field | Notes |
| :--- | :--- | :--- | :--- | :--- |
| 0 | 1 | `u8` | `kind` | `1`=Squeeze, `2`=DoubleTap, `3`=KeyDown, `4`=KeyUp, `5`=KeyTap, `6`=RightClick, `7`=Undo, `8`=Redo |
| 1 | 1 | `u8` | `modifiers` | Bit 0: Ctrl, Bit 1: Shift, Bit 2: Alt |
| 2 | 2 | `u16` | `vk_code` | Windows Virtual-Key code (for `KeyDown`/`KeyUp`/`KeyTap`) |
| 4 | 4 | `u32` | `reserved` | `0` |

## 4. Transports

- **USB-C (Phase 1):** Host connects to local `usbmuxd` (`127.0.0.1:27015`) and tunnels TCP (`TCP_NODELAY`) to iPad port `27350`.
- **LAN Wi-Fi (Phase 2):** mDNS (`_ipadpentablet._tcp.local.`), 6-digit PIN pairing, TLS control channel + AEAD-encrypted UDP datagrams.
