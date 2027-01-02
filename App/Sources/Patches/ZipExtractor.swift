// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Compression
import Foundation
import zlib

/// Unpacks a .zip into a folder. Handles stored and deflated entries (what every common
/// zip tool writes), including ZIP64 sizes, streaming each entry so large archives
/// (multi-gigabyte .rpa patches) never sit in memory.
enum ZipExtractor {
    enum Error: Swift.Error, LocalizedError {
        case notZip
        case corrupt
        case encrypted
        case unsupportedMethod(UInt16)
        case unsafePath(String)

        var errorDescription: String? {
            switch self {
            case .notZip: "That file isn't a zip archive."
            case .corrupt: "The zip archive is damaged."
            case .encrypted: "Password-protected zip archives aren't supported."
            case let .unsupportedMethod(method): "The zip uses a compression method Shiori can't read (\(method))."
            case let .unsafePath(path): "Invalid source path \(path)."
            }
        }
    }

    struct Entry {
        var path: String
        var method: UInt16
        var flags: UInt16
        var crc: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
        var isDirectory: Bool { path.hasSuffix("/") }
    }

    /// How far an extraction has got: bytes written of the total, and the file being written.
    typealias Progress = (_ written: UInt64, _ total: UInt64, _ file: String) -> Void

    /// Extracts every entry under `destination`. Returns the number of files written.
    @discardableResult
    static func extract(_ archive: URL, to destination: URL, progress: Progress? = nil) throws -> Int {
        let data = Archive(try Data(contentsOf: archive, options: .alwaysMapped))
        let entries = try centralDirectory(data)
        let fm = FileManager.default
        var written = 0
        let total = try entries.reduce(UInt64(0)) {
            let (sum, overflow) = $0.addingReportingOverflow($1.uncompressedSize)
            guard !overflow else { throw Error.corrupt }
            return sum
        }
        var done: UInt64 = 0
        for entry in entries {
            let target = try safeURL(entry.path, under: destination)
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            // macOS Finder adds resource-fork shadows; they aren't part of any patch.
            if entry.path.hasPrefix("__MACOSX/") || (entry.path as NSString).lastPathComponent == ".DS_Store" { continue }
            guard entry.flags & 1 == 0 else { throw Error.encrypted }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let base = done
            try write(entry, from: data, to: target) { progress?(base + $0, total, entry.path) }
            done += entry.uncompressedSize
            progress?(done, total, entry.path)
            written += 1
        }
        return written
    }

    static func safeURL(_ path: String, under root: URL) throws -> URL {
        let parts = path.split(separator: "/").filter { $0 != "." }.map(String.init)
        guard !path.hasPrefix("/"), !parts.contains(".."), !path.utf8.contains(0), !parts.isEmpty else { throw Error.unsafePath(path) }
        return parts.reduce(root) { $0.appendingPathComponent($1) }
    }

    // MARK: - Reading

    static func centralDirectory(_ data: Archive) throws -> [Entry] {
        guard let eocd = try findSignature(0x0605_4B50, in: data, minimumSize: 22) else { throw Error.notZip }
        var count = UInt64(try data.le16(eocd + 10))
        var directoryOffset = UInt64(try data.le32(eocd + 16))

        // ZIP64: the classic record holds 0xFFFF / 0xFFFFFFFF and a locator points further back.
        if count == 0xFFFF || directoryOffset == 0xFFFF_FFFF, eocd >= 20,
           try data.le32(eocd - 20) == 0x0706_4B50
        {
            let record = try int(data.le64(eocd - 20 + 8))
            guard record <= data.count - 56, try data.le32(record) == 0x0606_4B50 else { throw Error.corrupt }
            count = try data.le64(record + 32)
            directoryOffset = try data.le64(record + 48)
        }

        var entries: [Entry] = []
        var offset = try int(directoryOffset)
        for _ in 0 ..< count {
            guard try data.le32(offset) == 0x0201_4B50 else { throw Error.corrupt }
            let flags = try data.le16(offset + 8)
            let method = try data.le16(offset + 10)
            var compressed = UInt64(try data.le32(offset + 20))
            var uncompressed = UInt64(try data.le32(offset + 24))
            let nameLength = Int(try data.le16(offset + 28))
            let extraLength = Int(try data.le16(offset + 30))
            let commentLength = Int(try data.le16(offset + 32))
            var localOffset = UInt64(try data.le32(offset + 42))
            let nameData = try data.slice(offset + 46, nameLength)
            // Bit 11 marks UTF-8 names; older tools used CP437, which is ASCII for patch files.
            let name = String(decoding: nameData, as: UTF8.self)

            // ZIP64 extended information: only the fields that overflowed are present, in order.
            var extra = offset + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = try data.le16(extra)
                let size = Int(try data.le16(extra + 2))
                if id == 0x0001 {
                    var field = extra + 4
                    if uncompressed == 0xFFFF_FFFF { uncompressed = try data.le64(field); field += 8 }
                    if compressed == 0xFFFF_FFFF { compressed = try data.le64(field); field += 8 }
                    if localOffset == 0xFFFF_FFFF { localOffset = try data.le64(field) }
                }
                extra += 4 + size
            }

            // Sizes and offsets past the end of the archive can only be damage.
            guard compressed <= UInt64(data.count), localOffset < UInt64(data.count) else { throw Error.corrupt }
            entries.append(Entry(path: name.replacingOccurrences(of: "\\", with: "/"), method: method, flags: flags, crc: try data.le32(offset + 16),
                                 compressedSize: compressed, uncompressedSize: uncompressed, localHeaderOffset: localOffset))
            offset = extraEnd + commentLength
        }
        return entries
    }

    /// Writes one entry, reporting the bytes written so far every few megabytes.
    private static func write(_ entry: Entry, from data: Archive, to url: URL, progress: (UInt64) -> Void) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        var written: UInt64 = 0
        try read(entry, from: data) { chunk in
            try handle.write(contentsOf: chunk)
            written += UInt64(chunk.count)
            progress(written)
        }
    }

    /// The engine scan needs only a few markers and the start of Unity's data file.
    static func read(_ entry: Entry, from data: Archive, limit: Int? = nil, consume: (Data) throws -> Void) throws {
        guard entry.flags & 1 == 0 else { throw Error.encrypted }
        let local = try int(entry.localHeaderOffset)
        guard try data.le32(local) == 0x0403_4B50 else { throw Error.corrupt }
        let start = local + 30 + Int(try data.le16(local + 26)) + Int(try data.le16(local + 28))
        let length = try int(entry.compressedSize)
        guard start <= data.count, length <= data.count - start else { throw Error.corrupt }

        var total: UInt64 = 0
        var checksum: uLong = 0
        func emit(_ bytes: Data) throws -> Bool {
            try Task.checkCancellation()
            total += UInt64(bytes.count)
            guard total <= entry.uncompressedSize else { throw Error.corrupt }
            if let limit, total > UInt64(limit) {
                try consume(bytes.prefix(bytes.count - Int(total - UInt64(limit))))
                return false
            }
            checksum = bytes.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count)) }
            try consume(bytes)
            return true
        }

        switch entry.method {
        case 0:
            for offset in stride(from: 0, to: length, by: 1 << 20) {
                guard try emit(data.slice(start + offset, min(1 << 20, length - offset))) else { return }
            }
        case 8:
            try inflate(data, start: start, length: length, emit: emit)
        default:
            throw Error.unsupportedMethod(entry.method)
        }
        if let limit, total > UInt64(limit) { return }
        guard total == entry.uncompressedSize, checksum == entry.crc else { throw Error.corrupt }
    }

    /// Streams raw DEFLATE (Compression's ZLIB) into the file, 1 MiB at a time.
    private static func inflate(_ data: Archive, start: Int, length: Int, emit: (Data) throws -> Bool) throws {
        let bufferSize = 1 << 20
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { destination.deallocate() }
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw Error.corrupt
        }
        defer { compression_stream_destroy(streamPointer) }

        for offset in stride(from: 0, to: length, by: bufferSize) {
            let chunk = try data.slice(start + offset, min(bufferSize, length - offset))
            let last = offset + chunk.count == length
            let finished = try chunk.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Bool in
                streamPointer.pointee.src_ptr = source.bindMemory(to: UInt8.self).baseAddress!
                streamPointer.pointee.src_size = source.count
                repeat {
                    streamPointer.pointee.dst_ptr = destination
                    streamPointer.pointee.dst_size = bufferSize
                    let before = streamPointer.pointee.src_size
                    let flags = last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    let status = compression_stream_process(streamPointer, flags)
                    let produced = bufferSize - streamPointer.pointee.dst_size
                    if produced > 0 {
                        guard try emit(Data(bytes: destination, count: produced)) else { return true }
                    }
                    if status == COMPRESSION_STATUS_END { return true }
                    guard status == COMPRESSION_STATUS_OK, produced > 0 || streamPointer.pointee.src_size < before
                    else { throw Error.corrupt }
                } while last || streamPointer.pointee.src_size > 0
                return false
            }
            if finished { return }
        }
        throw Error.corrupt
    }

    /// A size or offset from the archive as an Int, or `corrupt` when it doesn't fit.
    private static func int(_ value: UInt64) throws -> Int {
        guard let result = Int(exactly: value) else { throw Error.corrupt }
        return result
    }

    private static func findSignature(_ signature: UInt32, in data: Archive, minimumSize: Int) throws -> Int? {
        guard data.count >= minimumSize else { return nil }
        let lowest = max(0, data.count - minimumSize - 0xFFFF)
        let tail = Archive(try data.slice(lowest, data.count - lowest))
        for offset in stride(from: data.count - minimumSize, through: lowest, by: -1)
            where (try? tail.le32(offset - lowest)) == signature
        {
            return offset
        }
        return nil
    }
}

extension ZipExtractor {
    /// A mapped file or a bounded random-access read from the source.
    struct Archive {
        let count: Int
        let read: (Int, Int) throws -> Data

        init(count: Int, read: @escaping (Int, Int) throws -> Data) {
            self.count = count
            self.read = read
        }

        init(_ data: Data) {
            self.init(count: data.count) { offset, count in
                let start = data.startIndex + offset
                return data[start ..< start + count]
            }
        }
    }
}

private extension ZipExtractor.Archive {
    func slice(_ offset: Int, _ count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= self.count, count <= self.count - offset else { throw ZipExtractor.Error.corrupt }
        return try read(offset, count)
    }

    func le16(_ offset: Int) throws -> UInt16 {
        try slice(offset, 2).reversed().reduce(0) { $0 << 8 | UInt16($1) }
    }

    func le32(_ offset: Int) throws -> UInt32 {
        try slice(offset, 4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    func le64(_ offset: Int) throws -> UInt64 {
        try slice(offset, 8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}
