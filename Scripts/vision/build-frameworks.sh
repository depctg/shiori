#!/bin/bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.

# Reuse the arm64 engine builds and their matching simulator slices as on Apple TV.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/Vendor/vision"
mkdir -p "$out"
work=$(mktemp -d "$out/tmp.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
for name in RenPy7 RenPy8 MetalANGLE ShioriKrkr ShioriMKXP ShioriSiglus ShioriVPX ShioriFFmpeg; do
    args=()
    for slice in device simulator; do
        if [[ $slice == device ]]; then
            src=ios-arm64; angle=ios-arm64_armv7; platform=visionos; bundle=XROS; sdk=xros
        else
            src=ios-arm64-simulator; angle=ios-arm64_i386_x86_64-simulator
            platform=visionossim; bundle=XRSimulator; sdk=xrsimulator
        fi
        dir="$work/$slice/$name"
        mkdir -p "$dir"
        input="Vendor/$name.xcframework/$src"
        case $name in
            ShioriVPX|ShioriFFmpeg)
                cp -R "$input/." "$dir"
                python3 Scripts/tv/retarget-macho.py "vision-$slice" "$dir"/*.a
                args+=(-library "$dir"/*.a -headers "$dir/Headers")
                continue ;;
            MetalANGLE) input="Vendor/renios/MetalANGLE.xcframework/$angle" ;;
        esac
        fw="$dir/$name.framework"
        cp -R "$input/$name.framework" "$fw"
        rm -rf "$fw/_CodeSignature"
        if [[ $(lipo -archs "$fw/$name") != arm64 ]]; then
            lipo -thin arm64 "$fw/$name" -output "$dir/thin"
            mv "$dir/thin" "$fw/$name"
        fi
        xcrun vtool -set-build-version "$platform" 26.0 "$(xcrun --sdk "$sdk" --show-sdk-version)" \
            -replace -output "$dir/bin" "$fw/$name"
        mv "$dir/bin" "$fw/$name"
        chmod +x "$fw/$name"
        plutil -replace MinimumOSVersion -string 26.0 "$fw/Info.plist"
        plutil -replace CFBundleSupportedPlatforms -json "[\"$bundle\"]" "$fw/Info.plist"
        plutil -replace DTPlatformName -string "$sdk" "$fw/Info.plist"
        # MetalANGLE also ships iPhone-only device and SDK metadata.
        if [[ $name == MetalANGLE ]]; then
            plutil -replace UIDeviceFamily -json '[7]' "$fw/Info.plist"
            for key in DTPlatformBuild DTPlatformVersion DTSDKBuild DTSDKName; do
                plutil -remove "$key" "$fw/Info.plist" || true
            done
        fi
        args+=(-framework "$fw")
    done
    xcodebuild -create-xcframework "${args[@]}" -output "$work/$name.xcframework"
    rm -rf "$out/$name.xcframework"
    mv "$work/$name.xcframework" "$out/"
done
