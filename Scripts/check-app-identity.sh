#!/bin/bash
# A version bump must not change which app owns login items or privacy grants.
set -euo pipefail
app=${1:?Expected Veil.app}
case ${2:?Expected Debug or Release} in
  Debug) id=com.veildawn.veil.debug; scheme=veil-debug ;;
  Release) id=com.veildawn.veil; scheme=veil ;;
  *) exit 2 ;;
esac
team=${3:-}
check() {
  if [[ "$1" != "$2" ]]; then
    echo "Unexpected $3 in $app (expected $2, got $1)" >&2
    exit 1
  fi
}
check_signature() {
  local signature
  signature=$(codesign -dv "$1" 2>&1)
  check "$(sed -n 's/^Identifier=//p' <<< "$signature")" "$2" "signing identifier for $1"
  if [[ -n "$team" ]]; then
    check "$(sed -n 's/^TeamIdentifier=//p' <<< "$signature")" "$team" "signing team for $1"
  fi
}
info="$app/Contents/Info.plist"
check "$(plutil -extract CFBundleIdentifier raw "$info")" "$id" "bundle ID"
check "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$info")" "$scheme" "URL scheme"
agents=("$app"/Contents/Library/LaunchAgents/*.plist)
check "${#agents[@]}" 1 "login item count"
check "$(basename "${agents[0]}")" "$id.veild.plist" "login item filename"
check "$(plutil -extract Label raw "${agents[0]}")" "$id.veild" "login item label"
check "$(plutil -extract AssociatedBundleIdentifiers json -o - "${agents[0]}")" "[\"$id\"]" "login item owner"
check_signature "$app" "$id"
check_signature "$app/Contents/MacOS/veild" "$id.veild"
if [[ -f "$app/Contents/MacOS/veil-link" ]]; then
  check_signature "$app/Contents/MacOS/veil-link" "$id.link"
fi
