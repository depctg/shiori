// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// What a game runs on, learned from the source layout before it's downloaded.
struct EngineScanResult: Codable, Equatable, Sendable {
    var engine: EngineMatch?
    var installSize: UInt64
    var scannedAt: Date
    /// Set when the scan itself failed.
    var error: String?
}

/// Whether Shiori can play a game, as far as its engine goes.
enum Playability: Equatable {
    case playable
    /// Ren'Py, but a version this build's runtime can't run.
    case needsRuntime(String)
    case unsupportedEngine(String)
    case unknownEngine
    /// A server-backed game (OnlineGames), whatever it's built with.
    case onlineGame
    /// An engine Shiori plays elsewhere but not on this device (KiriKiri, Siglus and
    /// CatSystem2 on Apple TV), with the sentence saying so.
    case notOnThisDevice(String)

    /// Engines whose runtimes aren't built for Apple TV yet (their game views are left out
    /// of the tvOS app), so Play is never offered there.
    static let iOSOnlyEngines: Set<String> = ["kirikiri", "siglus", "catsystem2"]

    static func notOnAppleTVMessage(_ engine: String) -> String {
        "\(EngineDetection.displayName(for: engine)) games play on an iPhone or iPad, not on Apple TV yet."
    }

    /// For a particular game: online games first, then by engine.
    init(_ engine: EngineMatch?, appID: UInt32) {
        if OnlineGames.contains(appID) { self = .onlineGame; return }
        self.init(engine)
    }

    init(_ engine: EngineMatch?) {
        guard let engine else { self = .unknownEngine; return }
        #if os(tvOS)
        if Self.iOSOnlyEngines.contains(engine.engine) {
            self = .notOnThisDevice(Self.notOnAppleTVMessage(engine.engine))
            return
        }
        #endif
        if ["artemis", "kirikiri", "siglus", "luca", "catsystem2"].contains(engine.engine) { self = .playable; return }
        guard engine.engine == RenPyEngine.id else {
            self = .unsupportedEngine(EngineDetection.displayName(for: engine.engine))
            return
        }
        if let problem = RenPyEngine.incompatibility(engine) {
            self = .needsRuntime(problem)
        } else {
            self = .playable
        }
    }

    /// Short label for badges: "Ren'Py 8", "Ren'Py 7", "Kirikiri", "?".
    static func badge(_ engine: EngineMatch?) -> String {
        guard let engine else { return "Unknown engine" }
        let name = EngineDetection.displayName(for: engine.engine)
        if engine.engine == RenPyEngine.id, let major = engine.version?.split(separator: ".").first {
            return "\(name) \(major)"
        }
        return name
    }

    static func badge(_ engine: EngineMatch?, appID: UInt32) -> String {
        OnlineGames.contains(appID) ? OnlineGames.badge : badge(engine)
    }

    /// "Unity 2018.4.0f1, Mono": what a Unity scan found, for the unsupported message.
    static func unityBuild(_ engine: EngineMatch?) -> String? {
        guard let engine, engine.engine == "unity" else { return nil }
        let parts = [engine.version, engine.details["backend"]].compactMap { $0 }
        return parts.isEmpty ? "Unity" : "Unity " + parts.joined(separator: ", ")
    }

    /// What the game page says about a game Shiori can't play.
    static func unsupportedMessage(_ engine: EngineMatch?, appID: UInt32) -> String? {
        if OnlineGames.contains(appID) { return OnlineGames.explanation }
        if let unity = unityBuild(engine) {
            return "Built with \(unity). Unity games can be downloaded and patched, not played."
        }
        return nil
    }
}

/// Detects engines from Files and keeps the results on disk.
@MainActor @Observable
final class EngineScanStore {
    private(set) var results: [UInt32: EngineScanResult] = [:]
    private(set) var scanning: UInt32?
    private(set) var queue: [UInt32] = []
    private var worker: Task<Void, Never>?
    private let sources: SourceLibrary

    /// Bumped when detection changes, so older results are scanned again.
    static let cacheName = "engine-scan-10.json"
    private static var url: URL { URL.shioriSupport.appendingPathComponent(cacheName) }

    init(sources: SourceLibrary) {
        self.sources = sources
        if let data = try? Data(contentsOf: Self.url),
           let saved = try? JSONDecoder().decode([String: EngineScanResult].self, from: data)
        {
            results = Dictionary(uniqueKeysWithValues: saved.compactMap { key, value in UInt32(key).map { ($0, value) } })
        }
    }

    func result(for appID: UInt32) -> EngineScanResult? { results[appID] }

    func record(_ result: EngineScanResult, for appID: UInt32) {
        results[appID] = result
        save()
    }

    #if !os(tvOS)
    /// Read the layout once for both the library ID and the original detector.
    func add(_ url: URL, replacing: UInt32?) async throws -> UInt32 {
        let location = try GameLocation.selection(url)
        let (gameID, result) = try await Self.inspect(location)
        let id = try sources.add(url, location: location, gameID: gameID, size: result.installSize, replacing: replacing)
        record(result, for: id)
        return id
    }

    @concurrent private static func inspect(_ location: GameLocation) async throws -> (UInt32, EngineScanResult) {
        try location.read { files in
            let id = files.gameID
            return (id, try detect(files, appID: id))
        }
    }
    #endif

    /// Queues games that haven't been scanned. Scans run one at a time, gently.
    func scan(_ appIDs: [UInt32], force: Bool = false) {
        for appID in appIDs where (force || results[appID] == nil) && !queue.contains(appID) && scanning != appID {
            queue.append(appID)
        }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !queue.isEmpty else { return }
        worker = Task {
            while let appID = queue.first {
                queue.removeFirst()
                guard let source = sources.source(appID) else { continue }
                scanning = appID
                let result = await Self.scanOne(source)
                scanning = nil
                guard var current = sources.source(appID) else { continue }
                if current.location != source.location {
                    queue.append(appID)
                    continue
                }
                if result.error == nil, result.installSize != current.game.estimatedSize {
                    current.game.estimatedSize = result.installSize
                    do { try sources.update(current) } catch { sources.libraryError = error.localizedDescription }
                }
                record(result, for: appID)
            }
            worker = nil
        }
    }

    private func save() {
        let encodable = Dictionary(uniqueKeysWithValues: results.map { (String($0.key), $0.value) })
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(encodable).write(to: Self.url, options: .atomic)
    }

    /// Mirrors the game's top-level layout (and the few files engines are recognised by)
    /// into a temporary folder, then runs the same detection used after a real download.
    @concurrent private static func scanOne(_ source: GameSource) async -> EngineScanResult {
        do {
            return try source.location.read { preview in
                try detect(preview, appID: source.id)
            }
        } catch {
            return EngineScanResult(engine: nil, installSize: 0, scannedAt: .now, error: error.localizedDescription)
        }
    }

    nonisolated static func detect(_ preview: GameFiles, appID: UInt32) throws -> EngineScanResult {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("scan-\(appID)-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Placeholders for everything two levels deep, plus a few deeper marker files.
        // Folders first (any path with children is a folder), then empty files.
        var markers: Set<String> = ["www/js/rpg_core.js", "js/rmmz_core.js", "resources/app/tyrano"]
        // A project may keep every script in a subfolder. One placeholder suffices.
        if let script = preview.items.first(where: { path, item in
            !item.isDirectory && path.hasPrefix("game/") && RenPyEngine.isGameFile(path)
        }) {
            markers.insert(script.key.lowercased())
        }
        // A Unity player one folder down (`WEE3 HD/WEE3_Data/…`) is looked at one level deeper.
        func unityNested(_ parts: [String]) -> Bool { parts.count >= 3 && parts[1].lowercased().hasSuffix("_data") }
        var folders = Set(preview.items.compactMap { $0.value.isDirectory && $0.key.split(separator: "/").count <= 2 ? $0.key : nil })
        for path in preview.items.keys {
            let parts = path.split(separator: "/").map(String.init)
            let limit = unityNested(parts) ? 4 : 3
            for depth in 1 ..< min(parts.count, limit) { folders.insert(parts.prefix(depth).joined(separator: "/")) }
        }
        for folder in folders {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for path in preview.items.keys where !folders.contains(path) {
            let parts = path.split(separator: "/").map(String.init)
            let depth = parts.count
            guard depth <= 2 || markers.contains(path.lowercased()) || (depth == 3 && unityNested(parts)) else { continue }
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        }
        // The files Ren'Py's version is read from.
        for path in ["renpy/vc_version.py", "renpy/__init__.py", "game/script_version.txt"] {
            if let data = try preview.contents(of: path, maxSize: 512 << 10) {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
        }
        var engine = EngineDetection.detect(gameRoot: root)
        // Unity: the version sits in the first bytes of the player's data (one chunk).
        if engine?.engine == "unity", let found = UnityLayout.find(in: root), let data = found.dataFolder {
            let folder = found.folder.isEmpty ? data : "\(found.folder)/\(data)"
            for name in UnityLayout.versionFiles {
                guard let path = preview.items.keys.first(where: { $0.lowercased() == "\(folder)/\(name)".lowercased() }),
                      let head = try preview.prefix(of: path, length: 256), !head.isEmpty else { continue }
                try head.prefix(4096).write(to: root.appendingPathComponent(path))
                engine = EngineDetection.detect(gameRoot: root)
                break
            }
        }
        return EngineScanResult(engine: engine, installSize: preview.totalSize, scannedAt: .now)
    }
}
