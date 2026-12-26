#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${1:?Expected arm64 or x86_64}"
version="${2:?Expected a version like 0.1.0}"
[[ "$arch" == arm64 || "$arch" == x86_64 ]] || exit 2
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || exit 2

Scripts/setup-sparkle.sh
# XcodeGen can still open optional includes on a clean checkout. Release
# needs no Debug signing overrides. Preserve any existing local settings.
if [[ ! -f .build/debug-signing.yml ]]; then
  printf '{}\n' > .build/debug-signing.yml
fi
xcodegen generate
lock_dir=Veil.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
mkdir -p "$lock_dir"
cp Package.resolved "$lock_dir/"
derived=".build/xcode-$arch"
xcodebuild -quiet -project Veil.xcodeproj -scheme VeilMac -configuration Release \
  -derivedDataPath "$derived" -destination 'generic/platform=macOS' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  ARCHS="$arch" ONLY_ACTIVE_ARCH=NO MARKETING_VERSION="$version" \
  CURRENT_PROJECT_VERSION="$version" VEIL_UPDATE_ARCH="$arch" \
  VEIL_RELEASE_REPOSITORY="${GITHUB_REPOSITORY:-veildawn/veil-macos}" build

app="$derived/Build/Products/Release/Veil.app"
# Ad-hoc veild and llama lack a shared Team ID. Distribution restores validation.
codesign --force --sign - --options runtime --timestamp=none --entitlements Apps/VeilMac/AdHoc.entitlements "$app/Contents/MacOS/veild"
# Incremental Xcode builds can update SwiftPM resource plists after sealing
# the app. Seal only the outer bundle, preserving the helpers' entitlements.
cp Apps/VeilMac/AdHoc.entitlements "$derived/Veil.entitlements"
/usr/libexec/PlistBuddy -c "Merge Apps/VeilMac/Veil.entitlements" "$derived/Veil.entitlements"
codesign --force --sign - --options runtime --timestamp=none --entitlements "$derived/Veil.entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
Scripts/check-app-identity.sh "$app" Release
contents="$app/Contents"
test -x "$contents/MacOS/BinaryDelta"
lipo "$contents/MacOS/BinaryDelta" -verify_arch "$arch"
cmp .build/update-tools/LICENSE "$contents/Resources/Licenses/LICENSE"
for removed in "$contents/MacOS/veil-browser" "$contents/Frameworks/Chromium Embedded Framework.framework" \
               "$contents"/Frameworks/veil-browser* "$contents/Resources/veil-kernel-version"; do
  if [[ -e "$removed" ]]; then
    echo "Unexpected embedded browser artifact: $removed" >&2
    exit 1
  fi
done
Scripts/check-app-dependencies.sh "$app" "$arch"
[[ "$(plutil -extract CFBundleShortVersionString raw "$contents/Info.plist")" == "$version" ]]

mkdir -p dist
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/Veil.app"
ln -s /Applications "$stage/Applications"
image="dist/Veil-$version-$arch.dmg"
hdiutil create -ov -volname Veil -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
hdiutil verify "$image"
