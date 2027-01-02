// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// A Files selection survives launches via its bookmark. A moved game follows the app's
/// Documents directory even when iOS changes the container path.
enum GameLocation: Codable, Equatable, Sendable {
    case files(bookmark: Data, name: String, folder: Bool)
    case local(folder: String)
    case sylphy(path: String)

    var isLocal: Bool {
        if case .local = self { return true }
        return false
    }

    var label: String {
        switch self {
        case let .files(_, name, _): name
        case .local: "On This Device"
        case let .sylphy(path): path
        }
    }

    var symbol: String {
        switch self {
        case let .files(_, _, folder): folder ? "folder" : "doc.zipper"
        case .local: "internaldrive"
        case .sylphy: "network"
        }
    }

    #if !os(tvOS)
    static func selection(_ url: URL) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        guard folder || url.pathExtension.lowercased() == "zip" else { throw ZipExtractor.Error.notZip }
        return .files(bookmark: try url.bookmarkData(options: .minimalBookmark), name: url.lastPathComponent, folder: folder)
    }
    #endif

    func resolve() throws -> URL {
        switch self {
        case .sylphy: throw CocoaError(.fileReadUnsupportedScheme)
        case let .local(folder):
            return URL.shioriDocuments.appending(path: "Games").appending(component: folder).appending(path: "base")
        case let .files(bookmark, _, _):
            #if !os(tvOS)
            var stale = false
            return try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            #else
            throw CocoaError(.fileReadUnsupportedScheme)
            #endif
        }
    }

    /// Keep the scope and the coordinated read open for the entire scan or copy.
    func read<T>(_ body: (GameFiles) throws -> T) async throws -> T {
        #if !os(tvOS)
        if case let .sylphy(path) = self {
            return try await withTaskExecutorPreference(SylphySession.queue) {
                try await body(GameFiles(sylphy: path))
            }
        }
        #endif
        let url = try resolve()
        if isLocal { return try body(GameFiles(folder: url, normalize: false)) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { coordinated in
            result = Result {
                if case .files(_, _, true) = self { return try body(GameFiles(folder: coordinated)) }
                return try body(GameFiles(zip: coordinated))
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}

struct GameSource: Codable, Identifiable {
    var game: LibraryGame
    var location: GameLocation
    var id: UInt32 { game.appID }
}

@MainActor @Observable
final class SourceLibrary {
    private(set) var entries: [GameSource] = []
    var library: [LibraryGame] { entries.map(\.game) }
    var libraryError: String?
    private static var url: URL { URL.shioriSupport.appending(path: "sources.json") }

    init() {
        #if DEBUG
        if ScreenshotLibrary.isOn {
            if let data = try? Data(contentsOf: URL.shioriSupport.appending(path: "library.json")),
               let games = try? JSONDecoder().decode([LibraryGame].self, from: data) {
                entries = games.map { GameSource(game: $0, location: .local(folder: String($0.id))) }
            }
            return
        }
        #endif
        do {
            entries = try JSONDecoder().decode([GameSource].self, from: Data(contentsOf: Self.url))
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            libraryError = error.localizedDescription
        }
    }

    func source(_ id: UInt32) -> GameSource? { entries.first { $0.id == id } }

    #if !os(tvOS)
    func add(_ location: GameLocation, gameID: UInt32, size: UInt64, replacing id: UInt32?) throws -> UInt32 {
        let existing: GameSource?
        if case .sylphy = location {
            existing = entries.first { $0.location == location }
        } else {
            let path = try location.resolve().standardizedFileURL.path
            existing = entries.first { (try? $0.location.resolve().standardizedFileURL.path) == path }
        }
        if let id, let existing, id != existing.id { throw CocoaError(.fileWriteFileExists) }
        if let id = id ?? existing?.id {
            guard var source = source(id) else { throw CocoaError(.fileNoSuchFile) }
            source.location = location
            source.game.estimatedSize = size
            try update(source)
            return id
        }

        // Separate copies added to one library get their own saves.
        var newID = gameID
        while source(newID) != nil { newID = (newID &+ 1) | 0x8000_0000 }
        let filename = (location.label as NSString).lastPathComponent
        let name = filename.lowercased().hasSuffix(".zip") ? String(filename.dropLast(4)) : filename
        let game = LibraryGame(appID: newID, name: name, isVisualNovel: true, estimatedSize: size)
        try save(entries + [GameSource(game: game, location: location)])
        return newID
    }
    #endif

    func update(_ source: GameSource) throws {
        guard let index = entries.firstIndex(where: { $0.id == source.id }) else { throw CocoaError(.fileNoSuchFile) }
        var updated = entries
        updated[index] = source
        try save(updated)
    }

    func remove(_ id: UInt32) throws { try save(entries.filter { $0.id != id }) }

    /// Adopt installed games from earlier builds without loading the old account cache.
    func adopt(_ record: GameRecord, folder: URL) {
        guard source(record.appID) == nil else { return }
        let game = LibraryGame(appID: record.appID, name: record.name, isVisualNovel: true, estimatedSize: record.sizeBytes)
        entries.append(GameSource(game: game, location: .local(folder: folder.lastPathComponent)))
    }

    private func save(_ updated: [GameSource]) throws {
        try FileManager.default.createDirectory(at: URL.shioriSupport, withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: Self.url, options: .atomic)
        entries = updated
        libraryError = nil
    }
}
