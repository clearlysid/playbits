-include local.mk

.PHONY: project mac mac-release open ipad ipad-install clean

VERSION ?= 1.0
BUILD_NUMBER ?= 1
SPARKLE_PUBLIC_ED_KEY ?=
PLAYBITS_DEV_TEAM ?=
PLAYBITS_SEED_DATA ?= 0
DEVICE ?=

project:
	SPARKLE_PUBLIC_ED_KEY="$(SPARKLE_PUBLIC_ED_KEY)" PLAYBITS_DEV_TEAM="$(PLAYBITS_DEV_TEAM)" xcodegen generate

mac: project
	xcodebuild \
		-project Playbits.xcodeproj \
		-scheme Playbits \
		-configuration Debug \
		-destination 'platform=macOS' \
		-derivedDataPath .build-macos \
		MARKETING_VERSION="$(VERSION)" \
		CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
		SPARKLE_PUBLIC_ED_KEY="$(SPARKLE_PUBLIC_ED_KEY)" \
		build
	rm -rf Playbits.app
	cp -a .build-macos/Build/Products/Debug/Playbits.app Playbits.app
	codesign --force --deep --sign - Playbits.app 2>/dev/null || true

mac-release: project
	xcodebuild \
		-project Playbits.xcodeproj \
		-scheme Playbits \
		-configuration Release \
		-destination 'platform=macOS' \
		-derivedDataPath .build-macos \
		MARKETING_VERSION="$(VERSION)" \
		CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
		SPARKLE_PUBLIC_ED_KEY="$(SPARKLE_PUBLIC_ED_KEY)" \
		build
	rm -rf Playbits.app
	cp -a .build-macos/Build/Products/Release/Playbits.app Playbits.app
	codesign --force --deep --sign - Playbits.app 2>/dev/null || true

open: mac
	open Playbits.app

ipad: project
	PLAYBITS_SEED_DATA="$(PLAYBITS_SEED_DATA)" xcodebuild \
		-project Playbits.xcodeproj \
		-scheme Playbits-iOS \
		-destination 'generic/platform=iOS' \
		-derivedDataPath .build-ios \
		-allowProvisioningUpdates \
		build

ipad-install: ipad
	@if [ -z "$(DEVICE)" ]; then \
		echo "Usage: make ipad-install DEVICE=<UDID> PLAYBITS_DEV_TEAM=<TEAM_ID> (or set them in local.mk)"; \
		exit 1; \
	fi
	xcrun devicectl device install app --device "$(DEVICE)" .build-ios/Build/Products/Debug-iphoneos/Playbits.app

clean:
	rm -rf .build .build-macos .build-ios Playbits.app Playbits.xcodeproj dist
