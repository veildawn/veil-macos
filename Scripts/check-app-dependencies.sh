#!/bin/bash
# Check the bundle itself, independent of the build Mac's dyld cache.
set -euo pipefail
contents="${1:?Expected Veil.app}/Contents"
arch=${2:?Expected arm64 or x86_64}

for binary in "$contents"/MacOS/{Veil,veild}; do
  lipo "$binary" -verify_arch "$arch"
  dependencies=$(otool -arch "$arch" -L "$binary" | awk '/^[[:space:]]+@rpath\// {print $1}')
  [[ -n "$dependencies" ]] || continue
  paths=$(otool -arch "$arch" -l "$binary" | awk '/cmd LC_RPATH/ {getline; getline; print $2}')
  if ! grep -Fxq '@executable_path/../Frameworks' <<< "$paths"; then
    echo "$binary lacks a runpath for Contents/Frameworks" >&2
    exit 1
  fi
  while IFS= read -r dependency; do
    relative=${dependency#@rpath/}
    library="$contents/Frameworks/$relative"
    # Xcode puts the Debug app's own dylib beside its executable.
    if [[ -f "$contents/MacOS/$relative" ]] && grep -Fxq '@executable_path' <<< "$paths"; then
      library="$contents/MacOS/$relative"
    fi
    if [[ ! -f "$library" ]]; then
      echo "$binary requires missing $dependency ($arch)" >&2
      exit 1
    fi
    lipo "$library" -verify_arch "$arch"
  done <<< "$dependencies"
done
