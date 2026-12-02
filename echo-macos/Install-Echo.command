#!/bin/bash
set -euo pipefail

source_dir=$(cd "$(dirname "$0")" && pwd)
launch=1
if [[ $# -eq 0 ]]; then
    destination="$HOME/Applications/Echo.app"
elif [[ $# -eq 2 && ( "$1" = --build-only || "$1" = --solo-compilar ) ]]; then
    destination="$2"
    launch=0
else
    printf 'Usage: %s [--build-only path/to/Echo.app]\n' "$0" >&2
    exit 2
fi
[[ "$(uname -s)" = Darwin ]] || { echo "Run this installer on macOS." >&2; exit 1; }
version=$(sw_vers -productVersion)
[[ ${version%%.*} -ge 14 ]] || { echo "Echo requires macOS 14 or later." >&2; exit 1; }
if ! xcrun --find clang++ >/dev/null 2>&1; then
    echo "Run xcode-select --install to install the Apple Command Line Tools, then run this installer again." >&2
    exit 1
fi
[[ "$(basename "$destination")" = Echo.app ]] || { echo "The destination app must be named Echo.app." >&2; exit 2; }
parent=$(dirname "$destination")
mkdir -p "$parent"
stage=$(mktemp -d "$parent/.echo-build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Echo.app"
mkdir -p "$bundle/Contents/MacOS"
install -m 644 "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -O2 \
    -mmacosx-version-min=14.0 -Wall -Wno-deprecated-declarations "$source_dir"/src/*.mm \
    -framework AppKit -framework AVFoundation -framework AudioToolbox \
    -framework CoreMedia -framework CoreVideo -framework VideoToolbox -framework MetalKit \
    -framework Metal -framework QuartzCore -framework CoreImage -framework Network \
    -framework Security -framework CoreGraphics -framework Foundation \
    -framework UniformTypeIdentifiers -o "$bundle/Contents/MacOS/Echo"
# Finder can add these attributes to a new build in a synced Documents folder.
for attribute in com.apple.FinderInfo com.apple.ResourceFork; do
    /usr/bin/xattr -dr "$attribute" "$bundle" 2>/dev/null || true
done
codesign --force --sign - --identifier local.pulse.echo "$bundle"
codesign --verify --deep --strict "$bundle"

backup=''
if [[ -e "$destination" ]]; then
    previous=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$destination/Contents/Info.plist" 2>/dev/null || true)
    [[ "$previous" = local.pulse.echo ]] || { echo "Another application already exists at the destination." >&2; exit 1; }
    backup="$parent/Echo-previous-$(date +%Y%m%d-%H%M%S)-$$.app"
    mv "$destination" "$backup"
fi
if ! mv "$bundle" "$destination"; then
    [[ -z "$backup" ]] || mv "$backup" "$destination"
    exit 1
fi
echo "Echo is ready at $destination"
[[ -z "$backup" ]] || echo "Previous version saved to $backup"
if [[ "$launch" = 1 ]]; then open "$destination"; fi
