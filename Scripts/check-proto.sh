#!/usr/bin/env bash
# Fails when the committed Swift code is out of date with Proto/.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
"$ROOT/Scripts/gen-proto.sh" --out "$TMP/vp" "$TMP/link" >/dev/null
if ! diff -ru "$ROOT/Packages/VeilKit/Sources/VeilProtocol/Generated" "$TMP/vp" >/dev/null ||
   ! cmp -s "$ROOT/Packages/VeilHostKit/Sources/VeilHostServices/MobileLink/Generated/link.pb.swift" "$TMP/link/link.pb.swift"; then
  echo "check-proto: generated code is stale; run Scripts/gen-proto.sh" >&2
  exit 1
fi
echo "check-proto: ok"
