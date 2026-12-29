#!/bin/bash
# Only sync from a release Mac that already holds the correct Veil key.
set -euo pipefail
case "${1:-}" in
  sync|restore|check) ;;
  *) echo "Usage: $0 sync | restore | check" >&2; exit 2 ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"
expected="$(awk -F'"' '/^[[:space:]]*SUPublicEDKey:/ {print $2}' "$root/project.yml")"
[[ $expected =~ ^[A-Za-z0-9+/]{43}=$ ]] || { echo "Invalid SUPublicEDKey" >&2; exit 1; }
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root"/Scripts/ReleaseKey/{project.yml,Key.entitlements,main.swift,LocalKey.swift} "$work/"
cd "$work"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
xcodegen generate
xcodebuild -quiet -scheme VeilReleaseKey -project VeilReleaseKey.xcodeproj \
  -configuration Release -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath Data \
  -allowProvisioningUpdates build
Data/Build/Products/Release/VeilReleaseKey.app/Contents/MacOS/VeilReleaseKey "$1" "$expected"
