// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// What an engine recognised in a game folder.
struct EngineMatch: Codable, Equatable, Sendable {
    /// Stable engine id written to `game.json`, e.g. `renpy`.
    var engine: String
    /// Engine version as the game ships it, e.g. `7.3.5.606`, if it could be read.
    var version: String?
    /// Project relative to base/ and, for a bare resource folder, its expected name.
    var folder: String?
    var mount: String?
    /// Extra facts the runtime needs to decide whether it can launch the game.
    var details: [String: String] = [:]
}

/// The same case-insensitive view of an installed folder and a Files selection.
/// ZIPs need no directory entries. Keep the original spellings for launch.
struct GameLayout {
    let files: GameFiles
    private var paths: [String: String] = [:]
    private var listing: [String: Set<String>] = [:]
    private var scripts: Set<String> = []

    init(_ files: GameFiles) {
        self.files = files
        for (path, item) in files.items {
            let hasScript = !item.isDirectory && RenPyEngine.isGameFile(path.lowercased())
            var parent = ""
            var original = ""
            for part in path.split(separator: "/") {
                let name = part.lowercased()
                if hasScript { scripts.insert(parent) }
                listing[parent, default: []].insert(name)
                parent = parent.isEmpty ? name : parent + "/" + name
                original = original.isEmpty ? String(part) : original + "/" + part
                // A ZIP need not include entries for the parent directories.
                paths[parent] = original
            }
            if item.isDirectory && listing[parent] == nil { listing[parent] = [] }
        }
    }

    struct Folder {
        let layout: GameLayout
        let key: String
        var names: Set<String> { layout.listing[key] ?? [] }
        var containsScripts: Bool { layout.scripts.contains(key) }
        func path(_ name: String) -> String { key.isEmpty ? name : key + "/" + name }
        func file(_ name: String) -> String? {
            guard let actual = layout.paths[path(name)], layout.files.items[actual]?.isDirectory == false else { return nil }
            return actual
        }
        func child(_ name: String) -> Folder? {
            let key = path(name)
            return layout.listing[key] == nil ? nil : Folder(layout: layout, key: key)
        }
        func text(_ name: String) -> String? {
            guard let entry = file(name), let data = try? layout.files.contents(of: entry, maxSize: 512 << 10) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        var relativePath: String { layout.paths[key] ?? "" }

        /// Match either a complete project or its resource directory selected
        /// directly. Only the latter needs a directory added for launch.
        func resources(_ directory: String, containing marker: String, engine: String, version: String? = nil) -> EngineMatch? {
            if file(directory.lowercased() + "/" + marker) != nil {
                return EngineMatch(engine: engine, version: version)
            }
            guard file(marker) != nil else { return nil }
            return EngineMatch(engine: engine, version: version, mount: directory)
        }
    }

    var root: Folder { Folder(layout: self, key: "") }
}

enum EngineDetection {
    typealias Folder = GameLayout.Folder
    static let names = [
        "renpy": "Ren'Py", "artemis": "Artemis", "kirikiri": "Kirikiri", "siglus": "SiglusEngine",
        "luca": "Luca System", "nscripter": "NScripter", "yuris": "YU-RIS", "catsystem2": "CatSystem2",
        "tyrano": "TyranoScript", "rpgmaker": "RPG Maker", "mkxp-z": "mkxp-z", "unity": "Unity", "godot": "Godot"
    ]

    static func displayName(for id: String) -> String { names[id] ?? id }

    static func detect(gameRoot: URL) -> EngineMatch? {
        guard let files = try? GameFiles(folder: gameRoot, normalize: false) else { return nil }
        return detect(files)
    }

    /// Prefer the project at the selected root. Also accept a project alongside
    /// a readme or installer, one folder down. Never search inside arbitrary assets.
    static func detect(_ files: GameFiles) -> EngineMatch? {
        let root = GameLayout(files).root
        func detect(in folder: Folder) -> EngineMatch? {
            guard var result = match(folder) else { return nil }
            if result.folder == nil { result.folder = folder.relativePath }
            return result
        }
        if let result = detect(in: root) { return result }
        let children = root.names.compactMap { root.child($0) }.sorted { $0.key < $1.key }
        for child in children {
            if let result = detect(in: child) { return result }
        }
        return nil
    }

    private static func match(_ folder: Folder) -> EngineMatch? {
        let names = folder.names
        func found(_ id: String) -> EngineMatch { EngineMatch(engine: id) }
        if let renpy = RenPyEngine.detect(folder) { return renpy }
        if names.contains(where: { $0.hasSuffix(".pfs") || $0.contains(".pfs.") }) { return found("artemis") }
        if let artemis = folder.resources("system", containing: "first.iet", engine: "artemis") { return artemis }
        if folder.file("startup.tjs") != nil || folder.file("data.xp3") != nil { return found("kirikiri") }
        if let data = folder.child("data"), data.file("startup.tjs") != nil {
            return EngineMatch(engine: "kirikiri", folder: data.relativePath)
        }
        if names.contains(where: { $0.hasSuffix(".xp3") }) { return found("kirikiri") }
        if let rpg = RPGMaker.detect(folder) { return rpg }
        if names.contains(where: { ($0.hasPrefix("scene") && $0.hasSuffix(".pck")) ||
            ($0.hasPrefix("gameexe") && $0.hasSuffix(".dat")) || ($0.hasPrefix("siglusengine") && $0.hasSuffix(".exe")) }) {
            return found("siglus")
        }
        if let luca = folder.resources("files", containing: "script.pak", engine: "luca") { return luca }
        if names.contains("nscript.dat") || names.contains("0.txt") || names.contains("00.txt")
            || names.contains(where: { $0.hasSuffix(".nsa") }) { return found("nscripter") }
        if names.contains(where: { $0.hasSuffix(".ypf") }) { return found("yuris") }
        if names.contains("cs2.exe") || names.contains(where: { $0.hasSuffix(".int") }) { return found("catsystem2") }
        if folder.child("tyrano") != nil || folder.child("resources/app/tyrano") != nil { return found("tyrano") }
        if let unity = UnityLayout.match(folder) { return unity }
        if names.contains(where: { $0.hasSuffix(".pck") }) { return found("godot") }
        return nil
    }
}

extension EngineMatch {
    /// Present a nested project as base/, or supply the canonical directory a
    /// loose set of resources needs. Never move the installed files or saves.
    func launchFolder(in install: URL) throws -> URL {
        let relative = folder ?? ""
        guard !relative.isEmpty || mount != nil else { return install }
        let fm = FileManager.default
        let runner = URL.cachesDirectory.appending(path: "Projects").appending(component: install.lastPathComponent)
        if fm.fileExists(atPath: runner.path) { try fm.removeItem(at: runner) }
        try fm.createDirectory(at: runner, withIntermediateDirectories: true)
        for name in ["base", "patch", "saves", "logs"] {
            let original = install.appending(path: name)
            if name != "base" { try fm.createDirectory(at: original, withIntermediateDirectories: true) }
            var source = original
            var link = runner.appending(path: name)
            if name == "base" || name == "patch" {
                if !relative.isEmpty {
                    let nested = try ZipExtractor.safeURL(relative, under: original)
                    if name == "base" || fm.fileExists(atPath: nested.path) { source = nested }
                }
                if let mount, name == "base" || !fm.fileExists(atPath: source.appending(component: mount).path) {
                    try fm.createDirectory(at: link, withIntermediateDirectories: true)
                    link = try ZipExtractor.safeURL(mount, under: link)
                }
            }
            try fm.createSymbolicLink(at: link, withDestinationURL: source)
        }
        return runner
    }
}
