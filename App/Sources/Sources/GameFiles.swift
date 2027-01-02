// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation

/// A game's relative paths and sizes. Scanning and installing use the same root and
/// read files on demand, including when the game is inside a ZIP's enclosing folder.
struct GameFiles {
    struct Item {
        let size: UInt64
        let contents: Contents
        enum Contents {
            case directory
            case file(URL, modified: Date?)
            case entry(ZipExtractor.Entry)
            #if !os(tvOS)
            case sylphy(SylphySession, index: Int)
            #endif
        }
        var modified: Date? {
            if case let .file(_, modified) = contents { return modified }
            return nil
        }
        var isDirectory: Bool {
            if case .directory = contents { return true }
            return false
        }
    }

    private let archive: ZipExtractor.Archive?
    private(set) var items: [String: Item] = [:]
    private(set) var totalSize: UInt64 = 0

    init(zip: URL) throws {
        try self.init(archive: ZipExtractor.Archive(Data(contentsOf: zip, options: .alwaysMapped)))
    }

    private init(archive data: ZipExtractor.Archive) throws {
        archive = data
        for entry in try ZipExtractor.centralDirectory(data) {
            try add(entry.path, item: entry.isDirectory ? Item(size: 0, contents: .directory)
                : Item(size: entry.uncompressedSize, contents: .entry(entry)))
        }
        try normalizeRoot()
    }

    #if !os(tvOS)
    init(sylphy path: String) async throws {
        let session = try await SylphySession()
        let entries = try session.list(path)
        if let file = entries.first, file.path.isEmpty, let index = file.index {
            try self.init(archive: session.archive(index: index, size: file.size))
        } else {
            try self.init(session: session, entries: entries)
        }
    }

    private init(session: SylphySession, entries: [SylphySession.Entry]) throws {
        archive = nil
        for entry in entries {
            try Task.checkCancellation()
            if let index = entry.index {
                try add(entry.path, item: Item(size: entry.size, contents: .sylphy(session, index: index)))
            } else if entry.folder {
                try add(entry.path, item: Item(size: 0, contents: .directory))
            }
        }
        try normalizeRoot()
    }
    #endif

    init(folder: URL, normalize: Bool = true) throws {
        archive = nil
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var failure: Error?
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
            errorHandler: { _, error in failure = error; return false }) else { throw CocoaError(.fileReadNoSuchFile) }
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let values = try url.resourceValues(forKeys: Set(keys))
            let path = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
            guard values.isSymbolicLink != true else { throw ZipExtractor.Error.unsafePath(path) }
            if values.isDirectory == true {
                try add(path, item: Item(size: 0, contents: .directory))
            } else if values.isRegularFile == true {
                try add(path, item: Item(size: UInt64(values.fileSize ?? 0), contents: .file(url, modified: values.contentModificationDate)))
            }
        }
        if let failure { throw failure }
        if normalize { try normalizeRoot() }
    }

    private mutating func add(_ raw: String, item: Item) throws {
        let parts = raw.split(separator: "/").filter { $0 != "." }
        guard !raw.hasPrefix("/"), !parts.contains(".."), !raw.utf8.contains(0) else { throw ZipExtractor.Error.unsafePath(raw) }
        guard !parts.isEmpty, parts.first != "__MACOSX", parts.last != ".DS_Store" else { return }
        let path = parts.joined(separator: "/")
        guard items[path] == nil else { throw ZipExtractor.Error.corrupt }
        let (sum, overflow) = totalSize.addingReportingOverflow(item.size)
        guard !overflow, sum <= Int64.max else { throw ZipExtractor.Error.corrupt }
        items[path] = item
        totalSize = sum
    }

    private mutating func normalizeRoot() throws {
        guard let file = items.first(where: { !$0.value.isDirectory }) else { throw CocoaError(.fileReadCorruptFile) }
        // Leave engine-specific root directories (e.g. Luca's files/SCRIPT.PAK) intact.
        var prefix = ""
        for component in file.key.split(separator: "/").dropLast() {
            let name = component.lowercased()
            if ["files", "renpy", "www", "js", "resources", "tyrano"].contains(name) || name.hasSuffix("_data") { break }
            let next = prefix + component + "/"
            guard items.keys.allSatisfy({ $0.hasPrefix(next) || next.hasPrefix($0 + "/") }) else { break }
            // Artemis boots system/first.iet even when no archives accompany it.
            if name == "system", items.keys.contains(where: { $0.lowercased() == next.lowercased() + "first.iet" }) { break }
            // A Ren'Py project may contain only game/. Keep it under the project root.
            if component == "game", !items.keys.contains(where: { $0.hasPrefix(next + "game/") }),
               items.contains(where: { !$0.value.isDirectory && RenPyEngine.isGameFile($0.key) }) { break }
            prefix = next
        }
        if !prefix.isEmpty {
            var stripped: [String: Item] = [:]
            for (path, item) in items where path.hasPrefix(prefix) { stripped[String(path.dropFirst(prefix.count))] = item }
            items = stripped
        }
    }

    /// Use the same save and preferences key for identical game layouts on different
    /// devices, regardless of archive name, enclosing directory or compression.
    var gameID: UInt32 {
        let digest = fingerprint(forResume: false)
        return digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } | 0x8000_0000
    }

    /// A paused copy also needs to know whether the files themselves changed.
    func fingerprint(forResume: Bool) -> Data {
        var hash = SHA256()
        for (path, item) in items.sorted(by: { $0.key < $1.key }) {
            if item.isDirectory && !forResume { continue }
            hash.update(data: Data("\(path.precomposedStringWithCanonicalMapping)\0\(item.size)\0".utf8))
            if forResume {
                let revision: String
                switch item.contents {
                case .directory: revision = "d"
                #if !os(tvOS)
                case .sylphy: revision = "s" // Recheck each paused file against the live R.
                #endif
                case .entry(let entry): revision = "z\(entry.crc)"
                case .file(_, let modified): revision = modified.map { "f\($0.timeIntervalSinceReferenceDate)" } ?? UUID().uuidString
                }
                hash.update(data: Data("\(revision)\0".utf8))
            }
        }
        return Data(hash.finalize())
    }

    /// Consecutive ZIP members can share one network read.
    var transferItems: AnySequence<(key: String, value: Item)> {
        guard archive != nil else { return AnySequence(items) }
        func offset(_ item: Item) -> UInt64 {
            if case let .entry(entry) = item.contents { return entry.localHeaderOffset }
            return 0
        }
        return AnySequence(items.sorted { offset($0.value) < offset($1.value) })
    }

    func contents(of path: String, maxSize: Int) throws -> Data? {
        guard let item = items[path], !item.isDirectory, item.size <= maxSize else { return nil }
        return try prefix(of: path, length: maxSize)
    }

    func prefix(of path: String, length: Int) throws -> Data? {
        guard let item = items[path], !item.isDirectory else { return nil }
        var data = Data()
        try read(item, limit: length) { data.append($0) }
        return data
    }

    func read(_ item: Item, limit: Int? = nil, consume: (Data) throws -> Void) throws {
        switch item.contents {
        case .directory: return
        case let .entry(entry):
            guard let archive else { throw ZipExtractor.Error.corrupt }
            try ZipExtractor.read(entry, from: archive, limit: limit, consume: consume)
        #if !os(tvOS)
        case let .sylphy(session, index):
            let end = min(item.size, UInt64(limit ?? Int.max))
            var offset: UInt64 = 0
            while offset < end {
                let bytes = try session.read(index: index, offset: offset, count: Int(min(1 << 20, end - offset)))
                try consume(bytes)
                offset += UInt64(bytes.count)
            }
        #endif
        case let .file(url, _):
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var remaining = limit ?? Int.max
            while remaining > 0 {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: min(1 << 20, remaining)), !chunk.isEmpty else { break }
                try consume(chunk)
                remaining -= chunk.count
            }
        }
    }
}
