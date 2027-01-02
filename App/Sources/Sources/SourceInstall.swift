// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation
import zlib

struct DownloadProgress: Equatable, Sendable {
    enum Phase { case preparing, downloading, finishing }
    let phase: Phase
    let totalBytes: UInt64
    let completedBytes: UInt64
    var fraction: Double { totalBytes == 0 ? 0 : Double(completedBytes) / Double(totalBytes) }
}

struct VerifyProgress: Equatable, Sendable {
    let totalBytes: UInt64
    let checkedBytes: UInt64
    var fraction: Double { totalBytes == 0 ? 0 : Double(checkedBytes) / Double(totalBytes) }
}

struct VerifyReport {
    enum Problem {
        case missing, modified
        case wrongSize(expected: UInt64, actual: UInt64)
    }
    var checkedFiles: Int
    var problems: [String: Problem] = [:]
    var extraFiles: [String] = []
    var isClean: Bool { problems.isEmpty }
}

/// A private staging directory and the last downloaded file hashes for offline Verify Files.
/// Only a complete copy is published as base/. Saves and patches stay beside it.
struct SourceInstall: Sendable {
    let root: URL
    let stateDirectory: URL

    private struct Fingerprint: Codable {
        var size: UInt64
        var digest: Data
        var sourceModified: Date?
    }

    private struct Checkpoint: Codable {
        let revision: Data
        let hashes: [String: Fingerprint]
    }

    private var manifest: URL { stateDirectory.appending(path: "files.json") }
    var pending: URL { stateDirectory.appending(path: "transfer.json") }

    @concurrent func copy(from location: GameLocation,
                          progress: @Sendable (DownloadProgress) -> Void) async throws -> EngineScanResult {
        let fm = FileManager.default
        try fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: pending, options: .atomic)
        var staging = stateDirectory.appending(path: "staging")
        let checkpoint = stateDirectory.appending(path: "paused.json")
        return try await location.read { files in
            let scan = try EngineScanStore.detect(files)
            var hashes: [String: Fingerprint] = [:]
            if let data = try? Data(contentsOf: checkpoint),
               let paused = try? JSONDecoder().decode(Checkpoint.self, from: data),
               fm.fileExists(atPath: staging.path), paused.revision == files.fingerprint(forResume: true) {
                hashes = paused.hashes
                #if !os(tvOS)
                for (path, saved) in paused.hashes where saved.size > 0 {
                    guard case let .sylphy(session, index) = files.items[path]?.contents else { continue }
                    if try session.checksum(index: index) != saved.digest {
                        try fm.removeItem(at: staging)
                        hashes.removeAll()
                        break
                    }
                }
                #endif
            } else if fm.fileExists(atPath: staging.path) {
                try fm.removeItem(at: staging)
            }
            if fm.fileExists(atPath: checkpoint.path) { try fm.removeItem(at: checkpoint) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try staging.setResourceValues(values)
            defer {
                // Only fully written files can be reused after a pause.
                if Task.isCancelled, fm.fileExists(atPath: staging.path) {
                    let paused = Checkpoint(revision: files.fingerprint(forResume: true), hashes: hashes)
                    try? JSONEncoder().encode(paused).write(to: checkpoint, options: .atomic)
                }
                if !fm.fileExists(atPath: checkpoint.path) { try? fm.removeItem(at: staging) }
            }
            var done = hashes.values.reduce(UInt64(0)) { $0 + $1.size }
            var gate = ProgressGate()
            for (path, item) in files.transferItems where hashes[path] == nil {
                try Task.checkCancellation()
                let target = try ZipExtractor.safeURL(path, under: staging)
                try fm.createDirectory(at: item.isDirectory ? target : target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if item.isDirectory { continue }
                hashes[path] = try Self.copyFile(item, from: files, to: target) { count in
                    done += count
                    let update = DownloadProgress(phase: .downloading, totalBytes: files.totalSize, completedBytes: done)
                    if gate.admit(update.fraction) { progress(update) }
                }
            }
            try Task.checkCancellation()
            progress(DownloadProgress(phase: .finishing, totalBytes: done, completedBytes: done))
            try JSONEncoder().encode(hashes).write(to: manifest, options: .atomic)
            // An interrupted publication may have left an empty base folder.
            if fm.fileExists(atPath: root.path) {
                guard try fm.contentsOfDirectory(atPath: root.path).isEmpty else { throw CocoaError(.fileWriteFileExists) }
                try fm.removeItem(at: root)
            }
            try fm.moveItem(at: staging, to: root)
            return scan
        }
    }

    private static func copyFile(_ item: GameFiles.Item, from files: GameFiles, to target: URL,
                                 progress: (UInt64) -> Void) throws -> Fingerprint {
        try Data().write(to: target, options: .withoutOverwriting)
        var written: UInt64 = 0
        var hash = SHA256()
        do {
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            try files.read(item) { bytes in
                try handle.write(contentsOf: bytes)
                hash.update(data: bytes)
                written += UInt64(bytes.count)
                progress(UInt64(bytes.count))
            }
            guard written == item.size else { throw CocoaError(.fileReadCorruptFile) }
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        return Fingerprint(size: written, digest: Data(hash.finalize()), sourceModified: item.modified)
    }

    /// Read the live source once under its Files security scope. Stage only repairs
    /// so a failed read leaves the installed game and its verification hashes intact.
    @concurrent func update(from location: GameLocation,
                            progress: @Sendable (DownloadProgress) -> Void) async throws -> (EngineScanResult, Int) {
        guard !location.isLocal else { throw CocoaError(.fileReadUnsupportedScheme) }
        return try await location.read { source in
            let scan = try EngineScanStore.detect(source)
            let fm = FileManager.default
            let staging = stateDirectory.appending(path: "updating", directoryHint: .isDirectory)
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }
            let previous = try? JSONDecoder().decode([String: Fingerprint].self, from: Data(contentsOf: manifest))
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw ZipExtractor.Error.unsafePath(root.lastPathComponent)
            }
            let local = try GameFiles(folder: root, normalize: false)
            var hashes: [String: Fingerprint] = [:]
            var repairs: [(staged: URL, target: URL)] = []
            var directories: Set<URL> = []
            var checked: UInt64 = 0
            var gate = ProgressGate()
            func report(_ count: UInt64) {
                let value = DownloadProgress(phase: .downloading, totalBytes: source.totalSize, completedBytes: checked + count)
                if gate.admit(value.fraction) { progress(value) }
            }
            for (path, item) in source.transferItems {
                try Task.checkCancellation()
                if item.isDirectory {
                    if local.items[path] == nil { directories.insert(try ZipExtractor.safeURL(path, under: root)) }
                    continue
                }
                defer { checked += item.size }
                if let existing = local.items[path] {
                    guard !existing.isDirectory else { throw CocoaError(.fileWriteFileExists) }
                    if existing.size == item.size,
                       let match = try Self.matchingFile(existing, in: local, item: item, source: source, previous: previous?[path]) {
                        hashes[path] = match
                        report(item.size)
                        continue
                    }
                }
                let target = try ZipExtractor.safeURL(path, under: root)
                let staged = try ZipExtractor.safeURL(path, under: staging)
                try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
                var written: UInt64 = 0
                hashes[path] = try Self.copyFile(item, from: source, to: staged) { count in
                    written += count
                    report(written)
                }
                directories.insert(target.deletingLastPathComponent())
                repairs.append((staged, target))
            }
            try Task.checkCancellation()
            progress(DownloadProgress(phase: .finishing, totalBytes: checked, completedBytes: checked))
            // Prepare the full manifest and destination directories before replacing
            // any files. Unrelated files, saves and patches stay where they are.
            let newManifest = stateDirectory.appending(path: "updated-files.json")
            defer { try? fm.removeItem(at: newManifest) }
            try JSONEncoder().encode(hashes).write(to: newManifest, options: .atomic)
            for directory in directories { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
            try Task.checkCancellation()
            for (staged, target) in repairs {
                _ = try fm.replaceItemAt(target, withItemAt: staged, options: .usingNewMetadataOnly)
            }
            _ = try fm.replaceItemAt(manifest, withItemAt: newManifest, options: .usingNewMetadataOnly)
            return (scan, repairs.count)
        }
    }

    /// ZIP metadata already has each checksum. For folders, reuse a known source
    /// hash only while its size and modification time match. Always check local bytes.
    private static func matchingFile(_ existing: GameFiles.Item, in local: GameFiles, item: GameFiles.Item,
                                     source: GameFiles, previous: Fingerprint?) throws -> Fingerprint? {
        var hash = SHA256()
        var checksum: uLong = 0
        try local.read(existing) { bytes in
            hash.update(data: bytes)
            if case .entry = item.contents {
                checksum = bytes.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count)) }
            }
        }
        let digest = Data(hash.finalize())
        switch item.contents {
        case .entry(let entry):
            guard checksum == entry.crc else { return nil }
        case .file:
            if let previous, previous.size == item.size, item.modified != nil, previous.sourceModified == item.modified {
                guard previous.digest == digest else { return nil }
            } else {
                var remote = SHA256()
                try source.read(item) { remote.update(data: $0) }
                guard Data(remote.finalize()) == digest else { return nil }
            }
        #if !os(tvOS)
        case let .sylphy(session, index):
            // Checksum runs on the owner, so unchanged files stay on the peer.
            if item.size > 0, try session.checksum(index: index) != digest { return nil }
        #endif
        case .directory: return nil
        }
        return Fingerprint(size: item.size, digest: digest, sourceModified: item.modified)
    }

    func verify(progress: (VerifyProgress) -> Void) throws -> VerifyReport {
        let hashes = try JSONDecoder().decode([String: Fingerprint].self, from: Data(contentsOf: manifest))
        let files = try GameFiles(folder: root, normalize: false)
        var report = VerifyReport(checkedFiles: hashes.count)
        report.extraFiles = files.items.compactMap { !$0.value.isDirectory && hashes[$0.key] == nil ? $0.key : nil }
        let total = hashes.values.reduce(UInt64(0)) { $0 + $1.size }
        var checked: UInt64 = 0
        var gate = ProgressGate()
        for (path, expected) in hashes {
            defer { checked += expected.size }
            guard let item = files.items[path], !item.isDirectory else { report.problems[path] = .missing; continue }
            guard item.size == expected.size else {
                report.problems[path] = .wrongSize(expected: expected.size, actual: item.size)
                continue
            }
            var hash = SHA256()
            var count = checked
            try files.read(item) { bytes in
                hash.update(data: bytes)
                count += UInt64(bytes.count)
                let update = VerifyProgress(totalBytes: total, checkedBytes: count)
                if gate.admit(update.fraction) { progress(update) }
            }
            if Data(hash.finalize()) != expected.digest { report.problems[path] = .modified }
        }
        return report
    }
}
