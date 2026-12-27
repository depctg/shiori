// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation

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

/// A private staging directory and the original file hashes for offline Verify Files.
/// Only a complete copy is published as base/. Saves and patches stay beside it.
struct SourceInstall: Sendable {
    let root: URL
    let stateDirectory: URL

    private struct Fingerprint: Codable {
        var size: UInt64
        var digest: Data
    }

    private struct Checkpoint: Codable {
        let revision: Data
        let hashes: [String: Fingerprint]
    }

    private var manifest: URL { stateDirectory.appending(path: "files.json") }
    var pending: URL { stateDirectory.appending(path: "transfer.json") }

    @concurrent func copy(from location: GameLocation, move: Bool,
                          progress: @Sendable (DownloadProgress) -> Void) async throws -> UInt64 {
        let fm = FileManager.default
        try fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(move).write(to: pending, options: .atomic)
        var staging = stateDirectory.appending(path: "staging")
        let checkpoint = stateDirectory.appending(path: "paused.json")
        return try location.read { files in
            var hashes: [String: Fingerprint] = [:]
            if let data = try? Data(contentsOf: checkpoint),
               let paused = try? JSONDecoder().decode(Checkpoint.self, from: data),
               fm.fileExists(atPath: staging.path), paused.revision == files.fingerprint(forResume: true) {
                hashes = paused.hashes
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
            for (path, item) in files.items where hashes[path] == nil {
                try Task.checkCancellation()
                let target = try ZipExtractor.safeURL(path, under: staging)
                try fm.createDirectory(at: item.isDirectory ? target : target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if item.isDirectory { continue }
                try Data().write(to: target, options: .withoutOverwriting)
                defer { if hashes[path] == nil { try? fm.removeItem(at: target) } }
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                var hash = SHA256()
                let start = done
                try files.read(item) { bytes in
                    try handle.write(contentsOf: bytes)
                    hash.update(data: bytes)
                    done += UInt64(bytes.count)
                    let update = DownloadProgress(phase: .downloading, totalBytes: files.totalSize, completedBytes: done)
                    if gate.admit(update.fraction) { progress(update) }
                }
                guard done - start == item.size else { throw CocoaError(.fileReadCorruptFile) }
                hashes[path] = Fingerprint(size: item.size, digest: Data(hash.finalize()))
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
            return done
        }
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
