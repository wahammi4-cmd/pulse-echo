#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O2 -mmacosx-version-min=14.0 \
    -Wall -Wno-deprecated-declarations -I "$root/src" "$root/tests/AudioPlayback.mm" "$root/src/Audio.mm" \
    -framework AppKit -framework AVFoundation -o "$build/check-audio"
"$build/check-audio"
