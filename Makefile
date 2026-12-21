# Veil developer entry points. Every Swift module, executable and test target
# lives in the root Package.swift (one build graph, one lockfile); the Mac app
# is assembled with XcodeGen + xcodebuild.

DEV_DATA ?= /tmp/veil-dev
DEV_SOCKET ?= /tmp/veil-dev.sock
# Every import must be a declared dependency, so the module rules hold at build time.
SWIFT_FLAGS := --explicit-target-dependency-import-check error

.PHONY: all build test check proto project app run-host cli-dev clean browser update-model-presets

all: build test check

build:
	swift build $(SWIFT_FLAGS) --build-tests

test:
	swift test $(SWIFT_FLAGS)

check:
	python3 Scripts/browser-release.py --check
	Scripts/check-architecture.sh
	Scripts/check-i18n.py
	Scripts/check-proto.sh
	Scripts/check-pseudoloc.py

proto:
	Scripts/gen-proto.sh

update-model-presets:
	python3 Scripts/model-presets.py

# Optional signed browser for integration tests and local Host overrides.
browser:
	python3 Scripts/browser-release.py --fetch

project:
	Scripts/setup-sparkle.sh
	python3 Scripts/debug-signing.py
	xcodegen generate

app: project
	xcodebuild -project Veil.xcodeproj -scheme VeilMac -configuration Debug -derivedDataPath .build/xcode -destination 'platform=macOS,arch=$(shell uname -m)' VEIL_LINK_EXECUTABLE="$(VEIL_LINK_EXECUTABLE)" build
	Scripts/check-app-identity.sh .build/xcode/Build/Products/Debug/Veil.app Debug "$(VEIL_TEAM_ID)"

# A development host with its own data, worktrees and socket; never touches ~/.veil.
run-host:
	swift build $(SWIFT_FLAGS) --product veild
	.build/debug/veild --data-dir $(DEV_DATA) --socket $(DEV_SOCKET) $(if $(VEIL_BROWSER_APP),--browser "$(VEIL_BROWSER_APP)")

# Prints the environment line that points `veil` and the app at the dev host.
cli-dev:
	@echo "export VEIL_SOCKET=$(DEV_SOCKET)"

clean:
	rm -rf .build Veil.xcodeproj
