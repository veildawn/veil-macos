#!/bin/bash
# Each supplied earlier DMG can produce a direct delta to the new release.
set -euo pipefail
cd "$(dirname "$0")/.."
arch=${1:?arm64 or x86_64}
version=${2:?version}
shift 2
[[ $arch == arm64 || $arch == x86_64 ]] || exit 2
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
repo=${GITHUB_REPOSITORY:-veildawn/veil-macos}
bin=.build/update-tools/bin
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
umask 077
# Keep explicit CI overrides in memory. Local releases use Veil's Keychain account.
signing_key=${SPARKLE_PRIVATE_KEY:-}
unset SPARKLE_PRIVATE_KEY
run_sparkle() {
  local tool=$1
  shift
  if [[ -n $signing_key ]]; then
    printf '%s' "$signing_key" | "$bin/$tool" --ed-key-file - "$@"
  else
    "$bin/$tool" --account com.veildawn.veil "$@"
  fi
}
if [[ -z ${VEIL_APPCAST_NOTES:-} ]]; then
  export VEIL_APPCAST_NOTES="$work/notes.xml"
  gh release view "v$version" -R "$repo" --json body --jq .body |
    python3 Scripts/appcast-notes.py > "$VEIL_APPCAST_NOTES"
fi
archives="$work/archives"
mkdir "$archives"
image="Veil-$version-$arch.dmg"
feed="appcast-$arch.xml"
cp "dist/$image" "$archives/"
for previous in "$@"; do
  [[ -n $previous ]] || continue
  [[ $previous == *-"$arch".dmg && ${previous##*/} != "$image" ]] || exit 2
  cp "$previous" "$archives/"
done
prefix="https://github.com/$repo/releases/download/v$version/"
run_sparkle generate_appcast --versions "$version" --maximum-deltas "$#" \
  --download-url-prefix "$prefix" --link "https://github.com/$repo/releases/tag/v$version" \
  -o "$archives/$feed" "$archives"
# Sparkle uses the same default delta filename for both CPU architectures.
# Give each asset a unique name before sealing the final feed.
python3 - "$archives" "$feed" "$arch" "$image" "$prefix" "$version" <<'PY'
import os
from pathlib import Path
import sys, xml.etree.ElementTree as ET
folder, feed, arch, image, prefix, version = sys.argv[1:]
path = Path(folder) / feed
xml = path.read_text()
ns = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
items = ET.fromstring(xml).findall('./channel/item')
if len(items) != 1 or items[0].findtext(ns+'version') != version:
    sys.exit('Unexpected appcast version')
if items[0].find('enclosure').get('url') != prefix+image:
    sys.exit('Unexpected full update URL')
for asset in items[0].iter('enclosure'):
    url = asset.get('url')
    file = path.parent / url.split('/')[-1]
    if not asset.get(ns+'edSignature') or url != prefix+file.name or int(asset.get('length')) != file.stat().st_size:
        sys.exit('Missing signature or invalid asset')
    if file.suffix == '.delta':
        source = asset.get(ns+'deltaFrom')
        if not source or not (path.parent / f'Veil-{source}-{arch}.dmg').is_file():
            sys.exit('Missing delta base')
        name = f'Veil{version}-{source}-{arch}.delta'
        file.rename(file.with_name(name))
        xml = xml.replace(url, prefix+name)
notes = Path(os.environ["VEIL_APPCAST_NOTES"]).read_text()
xml = xml.replace("</item>", notes + "</item>", 1)
descriptions = ET.fromstring(xml).findall("./channel/item/description")
if len(descriptions) != 2 or not all(d.text for d in descriptions):
    sys.exit("Missing localized release notes")
path.write_text(xml)
PY
run_sparkle sign_update "$archives/$feed"
run_sparkle sign_update --verify "$archives/$feed"
cp "$archives/$feed" dist/
chmod 644 "dist/$feed"
for delta in "$archives"/*-"$arch".delta; do
  if [[ -f "$delta" ]]; then cp "$delta" dist/; chmod 644 "dist/${delta##*/}"; fi
done
