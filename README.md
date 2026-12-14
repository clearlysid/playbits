# Playbits

Native Swift + Metal game streaming client for **Xbox** and **PlayStation** on **macOS** and **iPadOS**.

![Playbits Home Screen](screenshots/home.jpg)

## Features

- **Xbox Remote Play** — Standalone native WebRTC streaming with direct IPv4 P2P (bypasses slow Teredo relays).
- **PlayStation 4 & 5 Remote Play** — Powered by [`chiaki-ng`](https://github.com/streetpea/chiaki-ng) over PSN Internet (RUDP) or local LAN PIN.
- **Metal + MetalFX** — Zero-copy VideoToolbox decoding with MetalFX spatial upscaling, debanding, and CAS sharpening (`Esc` during stream).
- **Controller-First** — Full USB & Bluetooth gamepad navigation and CoreHaptics rumble.
- **Portable Credentials** — Accounts and consoles live in `~/Library/Application Support/Playbits/` (`⌘⇧D`) and carry over across builds.

## Dev Setup

Requires **macOS 15+**, **Xcode 16+**, and **Homebrew**.

### macOS

```bash
./scripts/setup-deps.sh
./build-app.sh
open Playbits.app
```

### iPadOS

```bash
./scripts/setup-deps.sh --ios
swift package resolve
PLAYBITS_DEV_TEAM="YOUR_TEAM_ID" python3 iOS/generate_xcodeproj.py
xcodebuild -project Playbits.xcodeproj -scheme Playbits -destination 'generic/platform=iOS' -derivedDataPath .build-ios -allowProvisioningUpdates build
```

Then install to a connected iPad:

```bash
xcrun devicectl device install app --device <DEVICE_UDID> .build-ios/Build/Products/Debug-iphoneos/Playbits.app
```

## License

GNU AGPL-3.0 (with OpenSSL exception) — see [LICENSE](LICENSE).
