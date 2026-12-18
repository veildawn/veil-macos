#!/bin/bash
# A Debug app can live in a different DerivedData directory from its host.
# Hash the host's inputs, excluding signing, build paths, tests and UI code.
set -euo pipefail
out="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/veil-host-build"
mkdir -p "$(dirname "$out")"
if [[ "${CONFIGURATION:-}" != Debug ]]; then
  if [[ ! -f "$out" || "$(cat "$out")" != "release" ]]; then
    printf 'release\n' > "$out"
  fi
  exit 0
fi
cd "$SRCROOT"
link="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/veil-link"
if [[ -n "${VEIL_LINK_EXECUTABLE:-}" ]]; then
  [[ -x "$VEIL_LINK_EXECUTABLE" ]] || { echo "error: VEIL_LINK_EXECUTABLE must be executable" >&2; exit 1; }
  install -m 755 "$VEIL_LINK_EXECUTABLE" "$link"
  codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$link"
else
  rm -f "$link"
fi
fingerprint=$(
  {
    printf '%s\n' "$XCODE_VERSION_ACTUAL" "$SDK_NAME" "$MACOSX_DEPLOYMENT_TARGET" "$MARKETING_VERSION"
    if [[ -f "$link" ]]; then shasum -a 256 < "$link"; fi
    find Apps/VeilHost/Sources Apps/VeilHost/Info.plist Packages/VeilHostKit/Sources \
      Packages/VeilKit/Sources/VeilProtocol Packages/VeilKit/Sources/VeilTransport \
      Package.swift Package.resolved -type f ! -name .DS_Store -print0 |
      xargs -0 /usr/bin/shasum -a 256 | LC_ALL=C sort
    if [[ -f Veil.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved ]]; then
      cat Veil.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
    fi
  } | /usr/bin/shasum -a 256 | cut -d' ' -f1
)
mkdir -p "$(dirname "$out")"
if [[ ! -f "$out" || "$(cat "$out")" != "$fingerprint" ]]; then
  printf '%s\n' "$fingerprint" > "$out"
fi
