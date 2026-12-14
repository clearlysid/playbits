# Playbits

**Stream games from yours or your friends' consoles or game subscriptions. Good luck, have fun!**

Playbits is a native **Swift + SwiftUI + Metal + MetalFX + VideoToolbox** game-streaming client for **macOS** and **iPadOS**, built for low-latency console streaming with a clean, game-controller-first interface.

---

## Features

- **Xbox Remote Play (xHome)** — 100% standalone native Swift MSAL / XSTS / xHome auth & signaling over `WebRTC.xcframework` with automatic **Teredo → direct public IPv4 P2P extraction** to avoid high-latency Teredo relays.
- **PlayStation 4 & 5 Remote Play** — Powered by native [`chiaki-ng`](https://github.com/streetpea/chiaki-ng) (`libchiaki`) with both **PSN OAuth + RUDP Internet Remote Play** and **LAN 8-digit PIN pairing**, VideoToolbox H.264/HEVC decoding, and low-latency Opus audio.
- **Apple Metal + MetalFX Pipeline** — Zero-copy `CVMetalTextureCache` video ingestion, Apple `MTLFXSpatialScaler` upscaling, H.264 debanding, AMD FidelityFX CAS sharpening, and live color/vibrance tuning (`Esc` HUD during streaming).
- **Controller-First UI** — Navigate consoles, launch streams, and feel CoreHaptics rumble using any USB or Bluetooth `GCController` (Xbox, DualSense, DualShock 4, etc.).
- **Extensible Architecture** — Built around platform-agnostic `StreamSource` and `StreamSession` protocols so additional sources (e.g. PC / Moonlight / Sunshine) plug straight into the same MetalFX renderer.
- **Portable Credentials** — Tokens and paired consoles live as plain JSON in `~/Library/Application Support/Playbits/` (macOS) so every new build carries over your setup automatically. Open it anytime from **Playbits → Open Credentials & Data Folder…** (`⌘⇧D`).

---

## Requirements

- **macOS 15+** (Apple Silicon recommended) with **Xcode 16+**
- **Homebrew** for building `libchiaki` dependencies
- *(Optional)* **iPadOS 18+** device + Apple Developer signing team for iPad deployment

---

## Quick Start (macOS)

1. **Install dependencies and build `libchiaki`:**
   ```bash
   chmod +x scripts/setup-deps.sh
   ./scripts/setup-deps.sh
   ```

2. **Build and package `Playbits.app`:**
   ```bash
   ./build-app.sh
   open Playbits.app
   ```
   *(Pass `./build-app.sh release` for an optimized release build.)*

3. **Connect your consoles:**
   - Select **+ Add Console** on the home screen.
   - **Xbox**: Sign in with Microsoft device code auth; your consoles appear automatically.
   - **PlayStation**: Sign in with PlayStation Network (for automatic discovery + Internet Remote Play) or pair over LAN with your PS5/PS4 8-digit Link Device PIN.

---

## Building for iPadOS

1. **Cross-compile `libchiaki` and its static deps for `ios-arm64`:**
   ```bash
   ./scripts/setup-deps.sh --ios
   ```

2. **Resolve SwiftPM packages once (fetches `WebRTC.xcframework`):**
   ```bash
   swift package resolve
   ```

3. **Generate the Xcode project and build for your iPad:**
   ```bash
   PLAYBITS_DEV_TEAM="YOUR_TEAM_ID" \
   PLAYBITS_BUNDLE_ID="play.bits.dev" \
   python3 iOS/generate_xcodeproj.py

   xcodebuild \
     -project Playbits.xcodeproj \
     -scheme Playbits \
     -configuration Debug \
     -destination 'generic/platform=iOS' \
     -derivedDataPath .build-ios \
     -allowProvisioningUpdates \
     build
   ```

4. **Install to a connected iPad:**
   ```bash
   xcrun devicectl list devices
   xcrun devicectl device install app --device <DEVICE_UDID> .build-ios/Build/Products/Debug-iphoneos/Playbits.app
   ```

---

## Project Structure

```text
Sources/
├── CChiaki/                 # C bridge & modulemap for libchiaki
└── Playbits/
    ├── Core/                # StreamSource, StreamSession, AppState, PlaybitsStorage
    ├── Input/               # GCController polling, navigation & CoreHaptics rumble
    ├── Rendering/           # MetalVideoRenderer, MetalFX, CAS/Deband shaders, VideoToolbox, Audio
    ├── Sources/
    │   ├── Xbox/            # MSAL/XSTS/xHome auth, signaling, Teredo IPv4, WebRTC session
    │   └── PlayStation/     # PSN OAuth, console store, libchiaki LAN + RUDP session
    └── UI/                  # ConsolePickerView, ActiveStreamView, AddConsoleSheet, PSNLoginSheet
iOS/                         # iPadOS Info.plist, AppIcon asset catalog, Xcode project generator
scripts/                     # Dependency setup & cross-compilation scripts
build-app.sh                 # macOS .app packager
```

---

## License

Licensed under the **GNU Affero General Public License v3.0 (AGPL-3.0)** (with OpenSSL linking exception), matching [`chiaki-ng`](https://github.com/streetpea/chiaki-ng). See [LICENSE](LICENSE) for details.
