#!/bin/bash
# Render a Debug window using the app's own view tree and an isolated host.
set -euo pipefail
cd "$(dirname "$0")/.."
bin="$PWD/.build/xcode/Build/Products/Debug/Veil.app/Contents/MacOS"
if [[ ! -x "$bin/Veil" || ! -x "$bin/veild" ]]; then
  echo "Run make app before previewing a window." >&2
  exit 1
fi
route=${1:-newThread}
size=${2:-1180x800}
appearance=${3:-light}
if [[ $# -gt 3 || ! "$size" =~ ^[1-9][0-9]*x[1-9][0-9]*$ || ! "$appearance" =~ ^(light|dark)$ ]]; then
  echo "Usage: Scripts/preview-window.sh [route] [WIDTHxHEIGHT] [light|dark]" >&2
  exit 2
fi
case "$route" in
  home|newThread|newTask|board|scheduled|usage|agents|skills|mcp|members|chats|onboarding) ;;
  *) echo "Unknown Veil route: $route" >&2; exit 2 ;;
esac
work=$(mktemp -d /tmp/veil-preview.XXXXXX)
cleanup() {
  for pid in "${app_pid:-}" "${host_pid:-}"; do
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
mkdir "$work/home"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" VEIL_SOCKET="$work/host.sock"
"$bin/veild" --no-login-shell --replay-agents 1 --data-dir "$work/data" --socket "$VEIL_SOCKET" >&2 &
host_pid=$!
for ((i=0; i<100; i++)); do
  [[ -S "$VEIL_SOCKET" ]] && break
  kill -0 "$host_pid" || break
  sleep 0.1
done
[[ -S "$VEIL_SOCKET" ]] || { echo "Preview host did not start." >&2; exit 1; }
"$bin/Veil" -onboarding.done YES -VeilRoute "$route" -VeilSnapshot "$work/view" \
  -VeilSnapshotSize "$size" -VeilAppearance "$appearance" >&2 &
app_pid=$!
for ((i=0; i<150; i++)); do
  if [[ -s "$work/view-latest.png" ]]; then
    out=$(mktemp -d /tmp/veil-window.XXXXXX)
    mv "$work/view-latest.png" "$out/$route.png"
    echo "$out/$route.png"
    exit 0
  fi
  kill -0 "$app_pid" && kill -0 "$host_pid" || break
  sleep 0.1
done
echo "The Debug app did not export a window snapshot." >&2
exit 1
