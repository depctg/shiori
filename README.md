# Shiori

This fork plays visual novels and RPG Maker games you own on iPhone, iPad and Apple Vision Pro. Open **+** in the library or **Settings → Game Sources** and select a ZIP or folder from Files or Sylphy for each game. Shiori checks their layout to identify the engine before installation.

- **Settings → Network → Sylphy** generates a node name for this device. Enter your 64-digit hexadecimal network key and leave the endpoint blank to discover nearby Sylphy servers via Bonjour. Enable discovery on the server and allow Local Network access on your device. An explicit `ws://` or `wss://` endpoint skips discovery. For optional Cloudflare Access, choose **Service Token** and enter the client ID and secret, or choose **Access Token** and enter the token. Both require a secure endpoint. Shiori accepts an `https://` address as `wss://` and stores credentials in this device’s Keychain. Changing the endpoint clears the Cloudflare credentials.
- **Game Sources → Find on Sylphy** searches with Sylphy’s built-in `find`. Enter part of a case-sensitive name or a pattern such as `Demo*.zip`. Select the matching ZIP or folder to link its full Sylphy path. Shiori reads namespaces and byte ranges directly through the native library. No Files export is needed.
- **Download** installs the game and keeps the link to the original source.
- **Files & Storage → Update** checks the linked source and copies new, changed, or missing files. Extra local files, saves, and patches stay in place. **Verify Files** checks the last downloaded version offline.
- **Settings → Save Sync → Choose Save Folder** lets you choose a shared folder in iCloud Drive on each device. Saves go in `Shiori/Saves` inside that folder.
- **Find Metadata** lets you search VNDB or Bangumi and choose a match for the title, artwork and release details.

Shiori doesn't include or sell games. The links below refer to the upstream project.

[Join the TestFlight beta](https://testflight.apple.com/join/p6CHjMne) · [Website](https://ocramer.com/apps/shiori) · [Support](https://ocramer.com/apps/shiori/support) · [Privacy Policy](https://ocramer.com/apps/shiori/privacy) · [Compatibility](https://compat.ocramer.com) · [Patches](https://github.com/OWCramer/shiori-patches)

## Engines

Shiori runs each game on a native runtime for its engine.

| Engine | Package | Runtime |
|---|---|---|
| Ren'Py 6.99–8 | in this repository (`App/RenPy`) | Ren'Py's own iOS runtime (renios), embedded CPython and SDL2 |
| RPG Maker XP, VX and VX Ace (experimental) | [mkxp-z-apple-mobile v42](https://github.com/mateo-m/mkxp-z-apple-mobile/tree/v42) | mkxp-z with embedded Ruby |
| KiriKiri / KiriKiri Z | [KiriKit](https://github.com/OWCramer/KiriKit) | krkr2's core with Shiori's environment and Metal compositor |
| Artemis | [ArtemisKit](https://github.com/OWCramer/ArtemisKit) | Shiori's own interpreter (Swift, Lua 5.1) |
| SiglusEngine | [SiglusKit](https://github.com/OWCramer/SiglusKit) | siglus_rs, patched |
| Luca System | [LucaKit](https://github.com/OWCramer/LucaKit) | Shiori's own interpreter (Swift) |
| CatSystem2 | [CatSystemKit](https://github.com/OWCramer/CatSystemKit) | Shiori's own interpreter (Swift), and the E-mote renderer KiriKit uses |

For RPG Maker, add a self-contained ZIP or folder in Files, then choose **Download** and **Play**. Shiori detects `Data/Scripts.rxdata`, `.rvdata`, `.rvdata2` and the corresponding RGSS archives. A project can be one folder below a readme. Shiori also recognizes a resource folder selected directly. Include any required graphics, fonts and audio.

Shiori uses Ruby 3.1 when the game or its patch includes a root `mkxp.json`. Otherwise it uses Ruby 1.8 for XP and VX, or Ruby 1.9 for VX Ace. MV and MZ use JavaScript and cannot run in mkxp-z. Save in the game before leaving, then reopen Shiori to return to the library.

Movies use an LGPL build of FFmpeg (`Scripts/ffmpeg`, see below).

## Building

Needs Xcode 26 or later, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and for the engine frameworks CMake, Ninja and Rust (`rustup target add aarch64-apple-ios aarch64-apple-ios-sim`).

The engine frameworks are prebuilt into `Vendor/` (git-ignored) by each repository's scripts. Check the repositories out side by side:

```sh
git clone https://github.com/depctg/shiori
git clone https://github.com/depctg/sylphy
git clone https://github.com/OWCramer/KiriKit
git clone https://github.com/OWCramer/SiglusKit
git clone https://github.com/OWCramer/LucaKit
```

Then build each one (every script is safe to re-run):

```sh
(cd shiori && Scripts/ffmpeg/fetch-ffmpeg.sh && Scripts/ffmpeg/build-ios-ffmpeg.sh)
(cd KiriKit && Scripts/krkr2/fetch.sh && Scripts/krkr2/build-framework.sh)
(cd SiglusKit && Scripts/siglus/fetch-siglus.sh && Scripts/siglus/build-ios-framework.sh)
(cd LucaKit && Scripts/luca/fetch-vpx.sh && Scripts/luca/build-ios-vpx.sh)
(cd shiori && Scripts/mkxp/build-frameworks.sh)
rustup toolchain install 1.89.0 --component rust-src --target aarch64-apple-ios,aarch64-apple-ios-sim
(cd shiori && SYLPHY_DIR="$PWD/../sylphy" Scripts/sylphy/build.sh)
(cd shiori && Scripts/build-renpy-runtimes.sh && Scripts/tv/build-renpy-tv.sh)
cp -R KiriKit/Vendor/ShioriKrkr.xcframework SiglusKit/Vendor/ShioriSiglus.xcframework LucaKit/Vendor/ShioriVPX.xcframework shiori/Vendor/
```

The Sylphy script builds a static XCFramework for arm64 devices and simulators. It uses the local Sylphy checkout (`f7c0d3d`, protocol `sylphy/23`), its Cargo lockfile and Rust’s standard library sources for visionOS. Set `SYLPHY_DIR` to override the default `../../rust/sylphy` relative to Shiori.

For Apple Vision Pro, run `Scripts/vision/build-frameworks.sh` from `shiori` after preparing the iOS frameworks. This builds arm64 device and simulator slices for the **ShioriVision** scheme. Games open in a separate window. Closing it returns to the library for engines that can restart. Ren’Py and mkxp-z sync saves and exit Shiori.

Then generate the project and open it:

```sh
cd shiori
xcodegen generate
open Shiori.xcodeproj
```

Set your own team in `Signing.local.xcconfig` (`DEVELOPMENT_TEAM = …`, not committed); the bundle and iCloud container IDs are Shiori's, so change them too for a build of your own.

The engine packages resolve from GitHub by version. To work on an engine and the app together, point the project at your checkouts with a `project.local.yml` (git-ignored) and generate from it:

```yaml
include: [project.yml]
packages:
  KiriKit:
    path: ../KiriKit
```

```sh
xcodegen generate --spec project.local.yml
```

## Licence

Shiori is free software under the [Mozilla Public License 2.0](LICENSE). Third-party components keep their own licences; the app shows their notices in Settings › About › Acknowledgements (`App/Resources/Acknowledgements`).

FFmpeg, FriBidi and pygame_sdl2 are LGPL and linked statically: the build scripts above rebuild them from source, so a modified copy can be linked into Shiori.

Shiori contains a modified version of [mkxp-z-apple-mobile](https://github.com/mateo-m/mkxp-z-apple-mobile/tree/v42) repackaged as an embedded framework. The build script verifies the [v42 mobile libraries](https://github.com/mateo-m/mkxp-z-apple-mobile/releases/tag/v42) and [ANGLE dependency](https://github.com/mateo-m/empo-deps/releases/tag/angle-2026-11-19). The mobile port ships under [GPLv3](https://github.com/mateo-m/mkxp-z-apple-mobile/blob/v42/LICENSE) with [additional terms](https://github.com/mateo-m/mkxp-z-apple-mobile/blob/v42/ADDITIONAL-TERMS.md).

mkxp-z-apple-mobile, Copyright (C) 2026 Mateo M., [https://github.com/mateo-m/mkxp-z-apple-mobile](https://github.com/mateo-m/mkxp-z-apple-mobile)

### FFmpeg (LGPL)

Shiori links FFmpeg n8.0.3 ([source](https://github.com/FFmpeg/FFmpeg/tree/n8.0.3)) statically, under the LGPL-2.1-or-later. `Scripts/ffmpeg/fetch-ffmpeg.sh` fetches that tag and `Scripts/ffmpeg/build-ios-ffmpeg.sh` builds it (`build-ffmpeg-macos.sh` for KiriKit's Mac harness) with `--disable-everything --disable-autodetect` and only: demuxers asf, mpegps and mpegvideo; decoders wmv1, wmv2, wmv3, vc1, wmav1, wmav2, wmapro, wmalossless, mpeg1video, mpeg2video, mp2 and mp3; parsers mpegvideo and mpegaudio. No GPL, non-free or version-3 parts are enabled.

To relink Shiori with a modified FFmpeg: change the source fetched into `Vendor/ffmpeg`, rerun `build-ios-ffmpeg.sh` (it writes `Vendor/ShioriFFmpeg.xcframework`), rebuild KiriKit and SiglusKit's frameworks as above so they pick it up, then rebuild the app. On request, the FFmpeg source and build scripts for any released version are available from me@ocramer.com.

Shiori isn't affiliated with or endorsed by Valve. Steam is a trademark of Valve Corporation.

## Contact

me@ocramer.com · security issues: see [SECURITY.md](SECURITY.md)
