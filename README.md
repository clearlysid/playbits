# Playbits

A game streaming app for Apple Platforms to stream Xbox, Playstation and (soon) Nvidia Geforce Now.

> Play = games, Bits = 0s & 1s we stream, gettit?

![Playbits Home Screen](screenshots/home.jpg)

- Remote Play for your Xbox/Playstation over Wi-fi/Internet via your accounts.
- Controller-first interface with full USB, Bluetooth and haptics support.
- Best-in-class Video Quality. Apple Silicon-powered spatial upscaling, de-banding and sharpening.

## Motivation

I built this to play GTA VI on my friends' consoles since I don't own one. Ended up learning about game streaming, improving media quality on-device and designing a controller-first UI.

> ...but don't Sony, Microsoft, etc already have apps... ?

Yes they do. Playbits is better for 2 reasons:
1. it uncaps the quality limits that those apps impose and makes full use of your internet bandwidth
2. it makes full use of your Apple Silicon to improve the quality as best as it can

My and my friends have been using this for:
1. enjoying our games across more devices
2. Doing sidequests or helping out each other when stuck
3. stream over Discord easily (discord on PS/Xbox is clunky)

This project helps bring some of the social aspect back to gaming, which I love!


## Development Guide

Requires **macOS 15+**, **Xcode 16+**, and **XcodeGen** (`brew install xcodegen`). `CChiaki`, `WebRTC`, and `Sparkle` are fetched automatically via SwiftPM.

### macOS

```bash
make open
```

Or open the generated Xcode project directly:

```bash
make project
open Playbits.xcodeproj
```

### iPadOS

```bash
make ipad PLAYBITS_DEV_TEAM="YOUR_TEAM_ID"
```

Then install to a connected iPad:

```bash
make ipad-install DEVICE="<DEVICE_UDID>" PLAYBITS_DEV_TEAM="YOUR_TEAM_ID"
```

Tip: save `PLAYBITS_DEV_TEAM` and `DEVICE` in a gitignored `local.mk` file so you can just run `make ipad-install`.

> Maintainers rebuilding `CChiaki.xcframework` from source can run `./scripts/build-chiaki-xcframework.sh --rebuild`.

## Prior Art

- [unknownskl/xbox-xcloud-player](https://github.com/unknownskl/xbox-xcloud-player)
- [chiaki-ng](https://github.com/chiaki-ng/chiaki-ng)

## License

GNU AGPL-3.0 (with OpenSSL exception) — see [LICENSE](LICENSE).
