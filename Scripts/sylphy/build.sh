#!/bin/bash
# This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
# If a copy of the MPL was not distributed with this file, You can obtain one at
# https://mozilla.org/MPL/2.0/.
set -euo pipefail
cd "$(dirname "$0")/../.."
sylphy=$(cd "${SYLPHY_DIR:-$PWD/../../rust/sylphy}" && pwd)
export RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-1.89.0}
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
mkdir -p build/sylphy Vendor
# Use the peer's own dependency versions without editing its checkout.
cp Scripts/sylphy/{Cargo.toml,lib.rs} "$sylphy/Cargo.lock" build/sylphy/
cd build/sylphy
ln -sfn "$sylphy" sylphy
libraries=()
for platform in ios-sim ios visionos visionos-sim; do
    target=aarch64-apple-$platform
    flags=(--lib)
    # Rust distributes iOS std, but visionOS needs std built from rust-src.
    unset XROS_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET
    if [[ $platform == visionos* ]]; then
        export XROS_DEPLOYMENT_TARGET=26.0
        flags+=(-Zbuild-std=std,panic_abort)
    else
        export IPHONEOS_DEPLOYMENT_TARGET=26.0
    fi
    RUSTC_BOOTSTRAP=1 cargo build --release --target "$target" --target-dir target "${flags[@]}"
    libraries+=(-library "$PWD/target/$target/release/libshiori_sylphy.a")
done
dest=../../Vendor/ShioriSylphy.xcframework
stage=$(mktemp -d "$PWD/output.XXXXXX")
xcodebuild -create-xcframework "${libraries[@]}" -output "$stage/ShioriSylphy.xcframework"
if [[ -d "$dest" ]]; then rm -r "$dest"; fi
mv "$stage/ShioriSylphy.xcframework" "$dest"
rmdir "$stage"
