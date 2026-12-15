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
| `0x01` | `HELLO` | Both | Capabilities handshake (version, screen width/height, codec bitmask) |
| `0x02` | `PING` | Both | Latency probe (`timestamp_us: u64`) |
| `0x03` | `PONG` | Both | Latency echo (`timestamp_us: u64`) |
| `0x10` | `STREAM_CONFIG` | Host → iPad | Active monitor rect, target fps, codec, bitrate |
| `0x11` | `VIDEO_FRAME` | Host → iPad | Encoded H.264/HEVC access unit (`frame_id`, `pts_us`, `flags`, Annex-B data) |
| `0x12` | `REQUEST_IDR` | iPad → Host | Request immediate keyframe |
| `0x20` | `PEN_EVENT` | iPad → Host | Apple Pencil Pro telemetry (24 bytes payload) |
| `0x21` | `ACTION_EVENT` | iPad → Host | Squeeze, double-tap, sidebar shortcut, or 2-finger gesture |

## 3. `PEN_EVENT` Payload (24 bytes)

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

## 4. Transports

- **USB-C (Phase 1):** Host connects to local `usbmuxd` (`127.0.0.1:27015`) and tunnels TCP (`TCP_NODELAY`) to iPad port `27350`.
- **LAN Wi-Fi (Phase 2):** mDNS (`_ipadpentablet._tcp.local.`), 6-digit PIN pairing, TLS control channel + AEAD-encrypted UDP datagrams for `VIDEO_FRAME` and `PEN_EVENT`.
