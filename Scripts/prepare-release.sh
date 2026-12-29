#!/bin/bash
# Only publish the contents of the freshly assembled, version-specific directory.
set -euo pipefail
cd "$(dirname "$0")/.."
version=${1:?version}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
team=${VEIL_TEAM_ID:?Set VEIL_TEAM_ID}
repo=${GITHUB_REPOSITORY:-veildawn/veil-macos}
count=${VEIL_DELTA_COUNT:-auto}
if [[ $count != auto && ! $count =~ ^[0-4]$ ]]; then
  echo "VEIL_DELTA_COUNT must be auto or 0–4" >&2
  exit 2
fi
# Restore once before both architectures start signing with the Veil account.
if [[ -z ${SPARKLE_PRIVATE_KEY:-} ]] && ! /usr/bin/security find-generic-password \
    -a com.veildawn.veil -s https://sparkle-project.org >/dev/null 2>&1; then
  Scripts/sparkle-key.sh restore
fi
Scripts/setup-sparkle.sh
previous=""
if [[ $count != 0 ]]; then
  previous=$(gh release list -R "$repo" --exclude-drafts --exclude-pre-releases --limit 40 --json tagName,publishedAt |
    python3 -c 'import datetime, json, re, sys
parse = lambda v: tuple(map(int, v.split(".")))
target, count = sys.argv[1:]
published = {item["tagName"][1:]: item.get("publishedAt") for item in json.load(sys.stdin)
             if re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", item["tagName"])}
versions = sorted((v for v in published if parse(v) < parse(target)), key=parse, reverse=True)
if count == "auto":
    now = datetime.datetime.now(datetime.timezone.utc)
    recent = [datetime.datetime.fromisoformat(published[v].replace("Z", "+00:00"))
              for v in versions[:2] if published[v]]
    count = 1 if len(recent) == 2 and min(recent) >= now - datetime.timedelta(days=1) else 2
print(*versions[:int(count)])' "$version" "$count")
fi
echo "VEIL_DELTA_COUNT=$count, candidate versions: ${previous:-none (full update only)}"

stage=$(mktemp -d "$PWD/dist/.prepare.XXXXXX")
cleanup() {
  wait
  for mount in "$stage"/*/mount; do
    if [[ -d "$mount/Veil.app" ]]; then hdiutil detach "$mount" || return 1; fi
  done
  rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$stage/assets"
# Snapshot the same release body for both signed feeds.
gh release view "v$version" -R "$repo" --json body --jq .body |
  python3 Scripts/appcast-notes.py > "$stage/notes.xml"

prepare_arch() {
  local arch=$1
  local work="$stage/$arch" mount="$stage/$arch/mount"
  mkdir -p "$mount"
  image="Veil-$version-$arch.dmg"
  hdiutil attach -readonly -nobrowse -mountpoint "$mount" "dist/$image" >/dev/null
  app="$mount/Veil.app"
  codesign --verify --deep --strict "$app"
  Scripts/check-app-identity.sh "$app" Release "$team"
  xcrun stapler validate "$app"
  spctl --assess --type execute -vv "$app"
  Scripts/check-app-dependencies.sh "$app" "$arch"
  plist="$app/Contents/Info.plist"
  [[ $(plutil -extract CFBundleVersion raw "$plist") == "$version" ]]
  [[ $(plutil -extract SUFeedURL raw "$plist") == "https://github.com/$repo/releases/latest/download/appcast-$arch.xml" ]]
  hdiutil detach "$mount"
  local sign_args=("$arch" "$version")
  for source in $previous; do
    name="Veil-$source-$arch.dmg"
    digest=$(gh release view "v$source" -R "$repo" --json assets --jq ".assets[] | select(.name == \"$name\") | .digest")
    if [[ ! $digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
      echo "Skipping $name without a published checksum" >&2
      continue
    fi
    if [[ -f "dist/$name" && "$digest" == "sha256:$(shasum -a 256 "dist/$name" | cut -d' ' -f1)" ]]; then
      ln -s "$PWD/dist/$name" "$work/$name"
    else
      if ! gh release download "v$source" -R "$repo" -D "$work" -p "$name"; then
        echo "Previous DMG unavailable: $name" >&2
        continue
      fi
      [[ "$digest" == "sha256:$(shasum -a 256 "$work/$name" | cut -d' ' -f1)" ]]
    fi
    sign_args+=("$work/$name")
  done
  VEIL_APPCAST_NOTES="$stage/notes.xml" Scripts/sign-release.sh "${sign_args[@]}"
  feed="appcast-$arch.xml"
  cp "dist/$image" "dist/$feed" "$stage/assets/"
  for delta in $(grep -Eo "[A-Za-z0-9._-]+-$arch\.delta" "dist/$feed" || true); do
    # Verify the patch can actually reconstruct a signed, launchable app.
    source=${delta#Veil"$version"-}
    source=${source%-"$arch".delta}
    [[ $source =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$work/Veil-$source-$arch.dmg" >/dev/null
    patched="$work/$source/Veil.app"
    mkdir -p "$work/$source"
    .build/update-tools/bin/BinaryDelta apply "$app" "$patched" "dist/$delta"
    hdiutil detach "$mount"
    codesign --verify --deep --strict "$patched"
    [[ $(plutil -extract CFBundleVersion raw "$patched/Contents/Info.plist") == "$version" ]]
    Scripts/check-app-dependencies.sh "$patched" "$arch"
    cp "dist/$delta" "$stage/assets/"
  done
}

prepare_arch arm64 &
arm_pid=$!
prepare_arch x86_64 &
intel_pid=$!
status=0
wait "$arm_pid" || status=$?
wait "$intel_pid" || status=$?
if (( status != 0 )); then exit "$status"; fi

(cd "$stage/assets" && shasum -a 256 -- * > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
out=$(mktemp -d "dist/v$version.XXXXXX")
mv "$stage/assets/"* "$out/"
echo "Release assets: $out"
