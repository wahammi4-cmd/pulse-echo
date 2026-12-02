#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O2 -Wall -Wextra \
    -Wno-deprecated-declarations -mmacosx-version-min=14.0 -I "$root/src" \
    "$root/tests/ClipboardFiles.mm" "$root/src/ClipboardFiles.mm" \
    -framework Foundation -framework CoreFoundation -o "$build/check-files"
mkdir -m 700 "$build/fixtures"
"$build/check-files" "$build/fixtures"
