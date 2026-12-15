# Playbits

A game streaming app for Apple Platforms to stream Xbox, Playstation and (soon) Nvidia Geforce Now. Play = games, Bits = what you stream, gettit?

![Playbits Home Screen](screenshots/home.jpg)

## Features

- Xbox and Playstation Remote Play: over Wi-fi or Internet with your PSN/Xbox accounts.
- Controller-first interface: with full USB, Bluetooth and haptics support.
- Best-in-class video quality: on-device spatial upscaling, de-banding, sharpening via Metal + MetalFX.

## Motivation

I made this to play GTA VI on my friends' consoles since I don't own one, but it turned into an opportunity to learn about game streaming, on-device media quality improvements and to design a controller-first UI -- so I decided to have fun with it.

> ...but don't Sony, Microsoft, etc already have apps...

Yes they do. Playbits is better for 2 reasons:
1. it uncaps the quality limits that those apps impose and makes full use of your internet bandwidth
2. it makes full use of your Apple Silicon to improve the quality as best as it can

Here's a few things we've been using this for:
1. Enjoying games we own across more devices
2. Doing GTA sidequests for each other
3. Helping friends stuck at at trickier sections of a game
4. Make streaming over Discord easier (streaming from a PS/Xbox is clunky)

Helps bring some of the social aspect back to gaming which I love.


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

## License

GNU AGPL-3.0 (with OpenSSL exception) — see [LICENSE](LICENSE).
