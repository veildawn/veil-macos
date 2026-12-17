#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# SwiftPM in Xcode 26 copies source catalogs into flat resource bundles.
# Compile them where Bundle.module looks. Newer toolchains already do this.
for module in VeilUI veil; do
  resources=".build/debug/Veil_$module.bundle"
  if [[ -d "$resources/Contents/Resources" ]]; then resources="$resources/Contents/Resources"; fi
  if [[ -f "$resources/Localizable.xcstrings" ]]; then
    xcrun xcstringstool compile "$resources/Localizable.xcstrings" --output-directory "$resources"
  fi
  if [[ -d "$resources/Assets.xcassets" ]]; then
    # AppKit cannot resolve a compiled catalog in an anonymous bundle.
    # Older SwiftPM generates only CFBundleDevelopmentRegion here.
    if [[ "$resources" == *.bundle ]]; then
      plist="$resources/Info.plist"
      if [[ ! -f "$plist" ]]; then plutil -create xml1 "$plist"; fi
      if ! plutil -extract CFBundleIdentifier raw -o - "$plist" >/dev/null 2>&1; then
        plutil -insert CFBundleIdentifier -string "com.veildawn.veil.tests.$module.resources" "$plist"
      fi
    fi
    xcrun actool "$resources/Assets.xcassets" --compile "$resources" --platform macosx \
      --minimum-deployment-target 14.0 --target-device mac
  fi
done
# On small runners, launching all suites together starves the socket, process
# and main-actor tests of execution time. Keep their real deadlines intact.
swift test --skip-build --no-parallel
