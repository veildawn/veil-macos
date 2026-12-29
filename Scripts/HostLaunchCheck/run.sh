#!/bin/bash
# Exercise the Release launcher and bundled daemon with no login item or user data.
set -euo pipefail
cd "$(dirname "$0")/../.."
products="$PWD/.build/xcode-$(uname -m)/Build/Products/Release"
source="${1:-$products/Veil.app}/Contents"
version=$(plutil -extract CFBundleShortVersionString raw "$source/Info.plist")
work=$(mktemp -d /tmp/veil-host.XXXXXX)
trap 'rm -rf "$work"' EXIT
app="$work/Check.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources" "$app/Frameworks" "$work/home"
cp "$source/MacOS/veild" "$app/MacOS/"
ditto "$source/Frameworks/llama.framework" "$app/Frameworks/llama.framework"
# Preserve the host's Frameworks runpath on older macOS versions.
for library in "$source"/Frameworks/libswift*.dylib; do
  if [[ -f "$library" ]]; then cp "$library" "$app/Frameworks/"; fi
done
# Release startup must not depend on the development fingerprint.
# Run once with the normal resource and once without it.
echo '{"CFBundleVersion":"42","CFBundleIdentifier":"local.veil.launch-check","CFBundleExecutable":"Check","CFBundlePackageType":"APPL"}' |
  plutil -convert xml1 -o "$app/Info.plist" -
swiftc -swift-version 6 -parse-as-library -I "$products" \
  Apps/VeilMac/Sources/HostLauncher.swift Scripts/HostLaunchCheck/Check.swift \
  "$products"/{VeilClientRuntime,VeilProtocol,VeilTransport,SwiftProtobuf,VeilMedia}.o \
  -o "$app/MacOS/Check"
unset VEIL_SOCKET
for run in 1 2; do
  if [[ $run == 2 ]]; then
    cp "$source/Resources/veil-host-build" "$app/Resources/"
    # The first launch created the schema. Reopen it with a 0.2.39 thread.
    sqlite3 -bail "$work/home/Library/Application Support/Veil/host.sqlite" < Scripts/HostLaunchCheck/legacy-delegation.sql
  fi
  CFFIXED_USER_HOME="$work/home" HOME="$work/home" "$app/MacOS/Check" "$work/home" "$version"
done
