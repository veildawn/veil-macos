#!/bin/bash
# Use the signed-in Xcode account for cloud-managed Developer ID and notarization.
set -euo pipefail
cd "$(dirname "$0")/.."
arch=${1:?arm64 or x86_64}
version=${2:?version}
[[ $arch == arm64 || $arch == x86_64 ]] || exit 2
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
team=${VEIL_TEAM_ID:?Set VEIL_TEAM_ID to the Apple Developer team}
product="$PWD/.build/xcode-$arch/Build/Products/Release/Veil.app"
plist="$product/Contents/Info.plist"
[[ $(plutil -extract CFBundleVersion raw "$plist") == "$version" ]]
[[ $(plutil -extract SUFeedURL raw "$plist") == "https://github.com/${GITHUB_REPOSITORY:-veildawn/veil-macos}/releases/latest/download/appcast-$arch.xml" ]]
Scripts/check-app-dependencies.sh "$product" "$arch"
codesign --verify --deep --strict "$product"
work="$PWD/.build/distribution/$version-$arch"
archive="$work/Veil.xcarchive"
app="$archive/Products/Applications/Veil.app"
if [[ ${3:-} != export ]]; then
  mkdir -p "$work"
  if [[ -e $archive ]]; then mv "$archive" "$work/Veil-$(date +%s).xcarchive"; fi
  ditto "$product" "$app"
  if [[ -n ${VEIL_LINK_EXECUTABLE:-} ]]; then
    lipo "$VEIL_LINK_EXECUTABLE" -verify_arch "$arch"
    link="$app/Contents/MacOS/veil-link"
    install -m 755 "$VEIL_LINK_EXECUTABLE" "$link"
    codesign --force --sign - --identifier com.veildawn.veil.link --options runtime --timestamp=none "$link"
  fi
  test -x "$app/Contents/MacOS/BinaryDelta"
  cmp .build/update-tools/LICENSE "$app/Contents/Resources/Licenses/LICENSE"
  # Drop both ad-hoc library-validation exceptions before export.
  codesign --force --sign - --options runtime --timestamp=none "$app/Contents/MacOS/veild"
  codesign --force --sign - --options runtime --timestamp=none --entitlements Apps/VeilMac/Veil.entitlements "$app"
  python3 - "$archive" "$arch" "$version" "$team" <<'PY'
import datetime, pathlib, plistlib, sys
archive, arch, version, team = sys.argv[1:]
root = pathlib.Path(archive)
properties = dict(ApplicationPath='Applications/Veil.app', Architectures=[arch],
                  CFBundleIdentifier='com.veildawn.veil', CFBundleShortVersionString=version,
                  CFBundleVersion=version, Team=team)
info = dict(ArchiveVersion=2, CreationDate=datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None),
            Name='Veil', SchemeName='VeilMac', ApplicationProperties=properties)
(root/'Info.plist').write_bytes(plistlib.dumps(info))
options = dict(method='developer-id', teamID=team, signingStyle='automatic', destination='upload')
(root.parent/'export.plist').write_bytes(plistlib.dumps(options))
PY
  xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/export.plist" \
    -exportPath "$work/submission" -allowProvisioningUpdates
fi
# An upload acknowledgement precedes Apple's review. Retry only pending reviews.
for attempt in {1..60}; do
  if xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$work/notarized" \
      > "$work/validation.log" 2>&1; then break; fi
  cat "$work/validation.log" >&2
  if ! grep -q "processing and not ready" "$work/validation.log" || [[ $attempt == 60 ]]; then
    exit 1
  fi
  sleep 30
done
signed="$work/notarized/Veil.app"
Scripts/check-app-dependencies.sh "$signed" "$arch"
codesign --verify --deep --strict "$signed"
Scripts/check-app-identity.sh "$signed" Release "$team"
xcrun stapler validate "$signed"
spctl --assess --type execute -vv "$signed"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto "$signed" "$stage/Veil.app"
ln -s /Applications "$stage/Applications"
mkdir -p dist
image="dist/Veil-$version-$arch.dmg"
hdiutil create -ov -volname Veil -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
hdiutil verify "$image"
