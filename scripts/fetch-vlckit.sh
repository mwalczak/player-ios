#!/bin/bash
# Gets VLC's engine (MobileVLCKit, LGPL 2.1) from VideoLAN into Vendor/, checked against a known sum.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=3.7.5-a213fd11-6de05adc
SHA256=a76f7a6cfcde4209b56f943e6e18400659d8a7a93ff482f8b1d059468d11e6be
if [ "$(cat Vendor/version 2>/dev/null)" = "$VERSION" ]; then exit 0; fi
rm -rf Vendor && mkdir -p Vendor
curl -fL --retry 3 -o Vendor/vlc.tar.xz "https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-$VERSION.tar.xz"
echo "$SHA256  Vendor/vlc.tar.xz" | shasum -a 256 -c -
tar xJf Vendor/vlc.tar.xz -C Vendor --strip-components=1 MobileVLCKit-binary/MobileVLCKit.xcframework MobileVLCKit-binary/COPYING.txt
# Symbols for debugging VLC itself: large, and not needed here.
rm -rf Vendor/vlc.tar.xz Vendor/MobileVLCKit.xcframework/*/dSYMs
for i in 0 1; do /usr/libexec/PlistBuddy -c "Delete :AvailableLibraries:$i:DebugSymbolsPath" Vendor/MobileVLCKit.xcframework/Info.plist; done
echo "$VERSION" > Vendor/version
