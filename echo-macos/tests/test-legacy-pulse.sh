#!/bin/bash
set -eu
mac=$(cd "$(dirname "$0")/.." && pwd)
temporary=$(mktemp -d -t echo-legacy-pulse)
trap 'rm -rf "$temporary"' EXIT
sources=()
for unit in "$mac"/src/*.mm; do
    [[ "$unit" == "$mac/src/main.mm" ]] || sources+=("$unit")
done
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O1 -mmacosx-version-min=14.0 \
    -Wall -Wno-deprecated-declarations "$mac/tests/LegacyPulse.mm" "${sources[@]}" \
    -framework AppKit -framework AVFoundation -framework AudioToolbox -framework CoreMedia \
    -framework CoreVideo -framework VideoToolbox -framework MetalKit -framework Metal \
    -framework QuartzCore -framework CoreImage -framework Network -framework Security \
    -framework CoreGraphics -framework Foundation -framework UniformTypeIdentifiers -o "$temporary/check"
"$temporary/check"
