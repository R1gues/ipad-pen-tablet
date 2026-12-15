# iPad Pen Tablet

Turn an **iPad Air M3 13" + Apple Pencil Pro** into a low-latency Windows drawing tablet over **USB-C (`usbmuxd`)** or **local Wi-Fi (LAN)**.

## Architecture

- **`host-windows/`** — Rust Windows host app (DXGI Desktop Duplication → Media Foundation HW H.264/HEVC encoder → USB/LAN transport + Windows Ink `InjectSyntheticPointerInput` + `egui` settings UI & system tray).
- **`client-ipad/`** — Native Swift + SwiftUI + UIKit + VideoToolbox + Metal iPad app (compiled via GitHub Actions `macos-latest` + `XcodeGen` into an unsigned `.ipa` for sideloading via **Sideloadly**).
- **`protocol/`** — Shared binary wire protocol specification (`SPEC.md`).

## Quick Start (Phase 0)

### Windows Host (Local Build)
```powershell
cd host-windows
cargo test
cargo run
```

### iPad Client (Cloud Build + Sideloadly)
1. Push this repo to GitHub.
2. Open **Actions → Build iPad Client (.ipa)** and download the `iPadPenClient-unsigned` artifact.
3. Plug your iPad Air M3 into Windows via USB-C and install the `.ipa` using **Sideloadly** with your free Apple ID (enable Wi-Fi auto-refresh for the 7-day cycle).
