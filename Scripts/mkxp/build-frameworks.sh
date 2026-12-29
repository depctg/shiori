#!/bin/bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.

# Link the Apple mobile port's pinned arm64 libraries into a private runtime. Its
# own SDL, ANGLE and Ruby symbols must not interpose on the other engines.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="$PWD/Vendor"
mkdir -p build/mkxp "$out/MKXP"
cd build/mkxp
fetch() {
    if [[ ! -f $1 ]]; then
        curl -fLsS --retry 3 "$2" -o "$1.part"
        mv "$1.part" "$1"
    fi
    echo "$3  $1" | shasum -a 256 -c
}
fetch release.tar.gz https://github.com/mateo-m/mkxp-z-apple-mobile/releases/download/v42/mkxp-z-ios.tar.gz \
    d00ba27bf0500402dc557676a6c203923b7bb138b76ff4555e2b305dfe7b17a8
fetch angle.tar.gz https://github.com/mateo-m/empo-deps/releases/download/angle-2026-11-19/angle-apple-prebuilt.tar.gz \
    89077b8af161d026da2400f91459d16aac4789db5b69bf5b515104dc4c765460
source_url=https://raw.githubusercontent.com/mateo-m/mkxp-z-apple-mobile/2e5aef4a7e6b5f6cf139b52071322e5ee64edae3
fetch LICENSE "$source_url/LICENSE" \
    3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986
fetch ADDITIONAL-TERMS.md "$source_url/ADDITIONAL-TERMS.md" \
    fa42dda695eff8d96d3128d2878af5fc2acfe21953cc85a546c23ebb26c7fb75
mkdir -p angle
tar -xzf release.tar.gz assets include licenses.json iphoneos iphonesimulator LINK
tar -xzf angle.tar.gz -C angle iphoneos iphonesimulator
cp include/app_bridge.h "$out/MKXP/"
python3 - > Acknowledgements.txt <<'PYTHON'
import json
from pathlib import Path
for notice in json.loads(Path("licenses.json").read_text()):
    print(notice["name"], notice["license"], notice["text"], "", sep="\n\n")
for file in ("LICENSE", "ADDITIONAL-TERMS.md"):
    print(Path(file).read_text())
PYTHON
echo '_mkxp_*' > exports
work=$(mktemp -d "$PWD/frameworks.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
args=()
for sdk in iphoneos iphonesimulator; do
    target=arm64-apple-ios26.0
    platform=iPhoneOS
    if [[ $sdk == iphonesimulator ]]; then
        target+=-simulator
        platform=iPhoneSimulator
    fi
    dir="$work/$sdk/ShioriMKXP.framework"
    mkdir -p "$dir"
    # LINK is the library and system framework list in the verified release.
    (cd "$sdk" && xcrun --sdk "$sdk" clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -dynamiclib -Wl,-install_name,@rpath/ShioriMKXP.framework/ShioriMKXP -Wl,-dead_strip,-x \
        -Wl,-exported_symbols_list,../exports -L"../angle/$sdk/lib" $(cat ../LINK) -o "$dir/ShioriMKXP")
    cp -R assets "$dir/Assets.bundle"
    cp -R "$sdk/ruby-stdlib" "$dir/Ruby"
    cp Acknowledgements.txt "$dir/"
    plutil -create xml1 "$dir/Info.plist"
    for pair in CFBundleIdentifier:com.depctg.shiori.mkxp CFBundlePackageType:FMWK CFBundleName:ShioriMKXP \
        CFBundleExecutable:ShioriMKXP CFBundleShortVersionString:1.0 CFBundleVersion:42 MinimumOSVersion:26.0 DTPlatformName:$sdk; do
        plutil -insert "${pair%%:*}" -string "${pair#*:}" "$dir/Info.plist"
    done
    plutil -insert CFBundleSupportedPlatforms -json "[\"$platform\"]" "$dir/Info.plist"
    args+=(-framework "$dir")
done
xcodebuild -create-xcframework "${args[@]}" -output "$work/ShioriMKXP.xcframework"
rm -rf "$out/ShioriMKXP.xcframework"
mv "$work/ShioriMKXP.xcframework" "$out/"
