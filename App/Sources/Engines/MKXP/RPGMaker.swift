// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

enum RPGMaker {
    static let id = "mkxp-z"
    static let versions = [
        (name: "XP", scripts: "rxdata", archive: "rgssad"),
        (name: "VX", scripts: "rvdata", archive: "rgss2a"),
        (name: "VX Ace", scripts: "rvdata2", archive: "rgss3a")
    ]

    static func detect(_ root: GameLayout.Folder) -> EngineMatch? {
        // MV and MZ use JavaScript, not RGSS.
        if ["js/rpg_core.js", "js/rmmz_core.js", "www/js/rpg_core.js", "www/js/rmmz_core.js"].contains(where: { root.file($0) != nil }) {
            return EngineMatch(engine: "rpgmaker")
        }
        for v in versions {
            let script = "scripts.\(v.scripts)"
            if let project = root.resources("Data", containing: script, engine: id, version: v.name) { return project }
            if let file = root.names.filter({ $0.hasSuffix("." + v.archive) && root.file($0) != nil }).min(),
               let archive = root.file(file) {
                return EngineMatch(engine: id, version: v.name, details: ["archive": (archive as NSString).lastPathComponent])
            }
        }
        // A custom Scripts path is common. A generic Game.ini is not enough.
        if let ini = root.text("game.ini")?.lowercased(), ini.contains("[game]"),
           let scripts = ini.split(whereSeparator: \.isNewline).first(where: {
               $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == "scripts"
           }), let value = scripts.split(separator: "=", maxSplits: 1).dropFirst().first {
            let path = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\", with: "/")
            guard root.file(path) != nil, let v = versions.first(where: { path.hasSuffix("." + $0.scripts) }) else { return nil }
            return EngineMatch(engine: id, version: v.name)
        }
        return nil
    }
}
