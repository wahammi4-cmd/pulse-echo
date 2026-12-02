#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O2 -mmacosx-version-min=14.0 \
    -Wall -Wno-deprecated-declarations -I "$root/src" "$root/tests/VideoColor.mm" "$root/src/Video.mm" \
    -framework AppKit -framework CoreGraphics -framework CoreImage -framework CoreMedia \
    -framework CoreVideo -framework Metal -framework MetalKit -framework QuartzCore \
    -framework VideoToolbox -o "$build/check-color"
"$build/check-color"
