.PHONY: project mac mac-release open ipad ipad-install clean

PLAYBITS_DEV_TEAM ?=
PLAYBITS_SEED_DATA ?= 0
DEVICE ?=

project:
	PLAYBITS_DEV_TEAM="$(PLAYBITS_DEV_TEAM)" xcodegen generate

mac:
	./build-app.sh debug

mac-release:
	./build-app.sh release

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
		echo "Usage: make ipad-install DEVICE=<UDID> PLAYBITS_DEV_TEAM=<TEAM_ID> [PLAYBITS_SEED_DATA=1]"; \
		exit 1; \
	fi
	xcrun devicectl device install app --device "$(DEVICE)" .build-ios/Build/Products/Debug-iphoneos/Playbits.app

clean:
	rm -rf .build .build-macos .build-ios Playbits.app Playbits.xcodeproj dist
