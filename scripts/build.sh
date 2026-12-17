#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
app=".build/Luma.app"
contents="$app/Contents"
identity=${SIGN_IDENTITY:--}
usb="$(brew --prefix libusb)"
mkdir -p "$contents"/{MacOS,Resources,Frameworks}
swiftc -swift-version 5 -target arm64-apple-macos15.0 -O -emit-library -module-name LumaCore \
    -Xlinker -install_name -Xlinker @rpath/libLumaCore.dylib engine/*.swift -o .build/libLumaCore.dylib
cargo build --release --locked
cp target/release/luma "$contents/MacOS/Luma"
cp .build/libLumaCore.dylib "$contents/Frameworks/"
codesign -f -s "$identity" "$contents/Frameworks/libLumaCore.dylib"
cp engine/Grade.metal "$contents/Resources/"
cp engine/Denoise.metal "$contents/Resources/"
cp src/Info.plist "$contents/"
install -m 755 "$usb/lib/libusb-1.0.dylib" "$contents/Frameworks/libusb-1.0.dylib"
install -m 644 "$usb/COPYING" "$contents/Resources/libusb-COPYING"
codesign -f -s "$identity" "$contents/Frameworks/libusb-1.0.dylib"
if [[ ! -f .build/Luma.icns || scripts/Icon.swift -nt .build/Luma.icns ]]; then
    swift scripts/Icon.swift
    iconutil -c icns .build/Luma.iconset
fi
cp .build/Luma.icns "$contents/Resources/"
flags=()
if [[ "$identity" != "-" ]]; then
    source scripts/extension.sh
elif [[ -e "$contents/Library/SystemExtensions" ]]; then
    echo "Use a fresh .build directory for unsigned builds." >&2
    exit 1
fi
codesign --force --sign "$identity" ${flags[@]+"${flags[@]}"} "$app"
codesign --verify --deep --strict "$app"
if [[ "${1:-}" == install ]]; then
    if pgrep -x Luma >/dev/null; then echo "Quit Luma before installing."; exit 1; fi
    destination="$HOME/Applications"
    [[ "$identity" == "-" ]] || destination=/Applications
    mkdir -p "$destination"
    if [[ -e "$destination/Luma.app" ]]; then
        [[ "$(plutil -extract CFBundleIdentifier raw -o - "$destination/Luma.app/Contents/Info.plist")" == com.andresmarpz.Luma ]] || exit 1
        mv "$destination/Luma.app" ".build/previous-$(date +%s).app"
    fi
    ditto "$app" "$destination/Luma.app"
    codesign --verify --deep --strict "$destination/Luma.app"
    echo "Installed $destination/Luma.app"
fi