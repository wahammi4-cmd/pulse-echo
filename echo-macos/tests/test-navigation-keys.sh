#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O2 -mmacosx-version-min=14.0 \
    -Wall -Wno-deprecated-declarations -I "$root/src" "$root/tests/NavigationKeys.mm" "$root/src/Input.mm" \
    -framework AppKit -framework Metal -framework MetalKit -o "$build/check-navigation"
"$build/check-navigation"
