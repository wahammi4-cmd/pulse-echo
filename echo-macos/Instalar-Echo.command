#!/bin/bash
set -euo pipefail

source_dir=$(cd "$(dirname "$0")" && pwd)
launch=1
if [[ $# -eq 0 ]]; then
    destination="$HOME/Applications/Echo.app"
elif [[ $# -eq 2 && "$1" = --solo-compilar ]]; then
    destination="$2"
    launch=0
else
    echo "Uso: $0 [--solo-compilar ruta/Echo.app]" >&2
    exit 2
fi
[[ "$(uname -s)" = Darwin ]] || { echo "Ejecuta este instalador en macOS." >&2; exit 1; }
version=$(sw_vers -productVersion)
[[ ${version%%.*} -ge 14 ]] || { echo "Echo requiere macOS 14 o posterior." >&2; exit 1; }
if ! xcrun --find clang++ >/dev/null 2>&1; then
    echo "Instala las herramientas de Apple con xcode-select --install y vuelve a abrir este archivo." >&2
    exit 1
fi
[[ "$(basename "$destination")" = Echo.app ]] || { echo "El destino debe llamarse Echo.app." >&2; exit 2; }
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
    [[ "$previous" = local.pulse.echo ]] || { echo "El destino contiene otra aplicación." >&2; exit 1; }
    backup="$parent/Echo-anterior-$(date +%Y%m%d-%H%M%S)-$$.app"
    mv "$destination" "$backup"
fi
if ! mv "$bundle" "$destination"; then
    [[ -z "$backup" ]] || mv "$backup" "$destination"
    exit 1
fi
echo "Echo: $destination"
[[ -z "$backup" ]] || echo "Versión anterior: $backup"
if [[ "$launch" = 1 ]]; then open "$destination"; fi
