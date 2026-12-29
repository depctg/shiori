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
    static let iOSOnlyEngines: Set<String> = ["kirikiri", "siglus", "catsystem2", RPGMaker.id]
    static let windowEngines: Set<String> = ["artemis", "kirikiri", "siglus", "luca", "catsystem2"]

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
        if Self.windowEngines.contains(engine.engine) || engine.engine == RPGMaker.id { self = .playable; return }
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
        if engine.engine == RPGMaker.id, let version = engine.version { return "RPG Maker \(version) · mkxp-z" }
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
    static let cacheName = "engine-scan-11.json"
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
    /// Read the layout once for both the library ID and engine detection.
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
            return (id, try detect(files))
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

    @concurrent private static func scanOne(_ source: GameSource) async -> EngineScanResult {
        do {
            return try source.location.read { preview in
                try detect(preview)
            }
        } catch {
            return EngineScanResult(engine: nil, installSize: 0, scannedAt: .now, error: error.localizedDescription)
        }
    }

    nonisolated static func detect(_ preview: GameFiles) throws -> EngineScanResult {
        try Task.checkCancellation()
        return EngineScanResult(engine: EngineDetection.detect(preview), installSize: preview.totalSize, scannedAt: .now)
    }
}
