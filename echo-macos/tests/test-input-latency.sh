#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -O2 -Wall -mmacosx-version-min=14.0 \
    -I "$root/src" "$root/tests/InputLatency.mm" -framework Foundation -framework CoreVideo \
    -o "$build/check-latency"
"$build/check-latency" "$build/test.csv"
