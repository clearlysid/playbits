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

Requires **macOS 15+**, **Xcode 16+**, and **Homebrew**.

### macOS

```bash
./scripts/setup-deps.sh
./build-app.sh
open Playbits.app
```

Or open the generated Xcode project directly:

```bash
xcodegen generate
open Playbits.xcodeproj
```

### iPadOS

```bash
./scripts/setup-deps.sh --ios
PLAYBITS_DEV_TEAM="YOUR_TEAM_ID" xcodegen generate
xcodebuild -project Playbits.xcodeproj -scheme Playbits-iOS -destination 'generic/platform=iOS' -derivedDataPath .build-ios -allowProvisioningUpdates build
```

Then install to a connected iPad:

```bash
xcrun devicectl device install app --device <DEVICE_UDID> .build-ios/Build/Products/Debug-iphoneos/Playbits.app
```

## License

GNU AGPL-3.0 (with OpenSSL exception) — see [LICENSE](LICENSE).
