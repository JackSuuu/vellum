#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

native="$PWD/native-mac"
output="$native/dist/Vellum Native.app"
work="$native/.build"
mkdir -p "$work"

npm exec -- vite build --config native-mac/editor/vite.config.mts --logLevel warn
swiftc -parse-as-library -O -target "$(uname -m)-apple-macosx14.0" "$native"/Sources/*.swift -o "$work/VellumNative"

bundle="$work/Vellum Native.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$work/VellumNative" "$bundle/Contents/MacOS/"
cp "$native/Info.plist" "$bundle/Contents/"
mkdir -p "$bundle/Contents/Resources/editor"
rsync -a --delete "$native/dist/editor/" "$bundle/Contents/Resources/editor/"
cp vendor/muya/LICENSE "$bundle/Contents/Resources/Muya-LICENSE.txt"

icons="$work/Vellum.iconset"
mkdir -p "$icons"
swift "$native/tools/DrawIcon.swift" "$work/Vellum-Icon.png"
for n in 16 32 128 256 512; do
    sips -z "$n" "$n" "$work/Vellum-Icon.png" --out "$icons/icon_${n}x${n}.png" >/dev/null
    n2=$((2*n))
    sips -z "$n2" "$n2" "$work/Vellum-Icon.png" --out "$icons/icon_${n}x${n}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$bundle/Contents/Resources/Vellum.icns"
codesign --force --sign - "$bundle"
mkdir -p "$output"
rsync -a --delete "$bundle/" "$output/"
codesign --verify --strict "$output"
printf 'Built %s\n' "$output"
