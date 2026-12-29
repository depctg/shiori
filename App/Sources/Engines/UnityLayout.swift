// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// A Windows Unity player build, recognised by its real layout rather than by any name
/// ending in `_data`: `UnityPlayer.dll`, or a `<Name>_Data/` folder holding the player's own
/// files. Shiori can't play Unity games; it records which Unity and
/// which scripting backend so the game page can say so.
enum UnityLayout {
    /// Files and folders only a Unity player's `<Name>_Data/` has.
    static let dataMarkers: Set<String> = ["globalgamemanagers", "data.unity3d", "level0", "maindata", "managed", "il2cpp_data"]
    /// Files a version string is read from: the first bytes of each start with it.
    static let versionFiles = ["globalgamemanagers", "data.unity3d", "maindata"]

    static func match(_ folder: GameLayout.Folder) -> EngineMatch? {
        let data = folder.names.filter { $0.hasSuffix("_data") }.sorted().compactMap { folder.child($0) }
            .first { !$0.names.isDisjoint(with: dataMarkers) }
        guard data != nil || folder.file("unityplayer.dll") != nil else { return nil }
        var match = EngineMatch(engine: "unity")
        if let data {
            for name in versionFiles {
                guard let path = data.file(name), let bytes = try? folder.layout.files.prefix(of: path, length: 256),
                      let version = version(inHeader: bytes) else { continue }
                match.version = version
                break
            }
        }
        if folder.names.contains("gameassembly.dll") || data?.names.contains("il2cpp_data") == true {
            match.details["backend"] = "IL2CPP"
        } else if data?.names.contains("managed") == true {
            match.details["backend"] = "Mono"
        }
        return match
    }

    static func version(inHeader head: Data) -> String? {
        // The header is binary with the version as a NUL-terminated ASCII string inside;
        // UnityFS also has an earlier "5.x.x" player-format string, so prefer a full
        // revision (with its f1/p3 suffix) and fall back to the first dotted number.
        let runs = head.split(separator: 0).compactMap { String(bytes: $0, encoding: .isoLatin1) }
        let full = /\d{1,4}\.\d{1,2}\.\d{1,3}[abfpx]\d{1,3}/
        let plain = /\d{1,4}\.\d{1,2}\.\d{1,3}/
        if let found = runs.lazy.compactMap({ $0.firstMatch(of: full) }).first { return String(found.output) }
        if let found = runs.lazy.compactMap({ $0.firstMatch(of: plain) }).first { return String(found.output) }
        return nil
    }
}
