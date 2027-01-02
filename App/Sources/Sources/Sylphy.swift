// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import Foundation
import Security

struct SylphyError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

/// The node identity and network key belong to this device, never to a game.
struct SylphySettings: Codable {
    var name: String
    var key = ""
    var endpoint = ""

    // Optional so existing Keychain profiles continue to decode.
    enum Cloudflare: Codable {
        case service(clientID: String, clientSecret: String)
        case token(String)
    }
    var cloudflare: Cloudflare?

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.owencramer.vnhub.sylphy",
         kSecAttrAccount as String: "network"]
    }

    static func load() throws -> Self {
        var query = Self.query
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            let defaults = UserDefaults.standard
            let name = defaults.string(forKey: "sylphyNode") ?? "shiori-" + UUID().uuidString.prefix(8).lowercased()
            defaults.set(name, forKey: "sylphyNode")
            return Self(name: name)
        }
        guard status == errSecSuccess, let data = result as? Data else { throw SylphyError("Unable to read Sylphy settings from Keychain.") }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    private var socketEndpoint: String {
        guard endpoint.hasPrefix("https://") else { return endpoint }
        return "wss://" + endpoint.dropFirst("https://".count)
    }

    /// Send credentials only inside the selected TLS endpoint. Sylphy owns
    /// the WebSocket handshake and the Cloudflare Access headers.
    func configuration(discovered: [[String: String]] = []) throws -> String {
        var destination: [String: Any] = ["url": socketEndpoint]
        if let cloudflare {
            guard socketEndpoint.hasPrefix("wss://") else { throw SylphyError("Cloudflare Access requires a wss:// endpoint.") }
            func credential(_ value: String) throws -> String {
                guard !value.isEmpty, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
                    throw SylphyError("Enter all Cloudflare Access credentials without spaces or line breaks.")
                }
                return value
            }
            switch cloudflare {
            case let .service(id, secret):
                destination["cloudflare_access"] = try ["client_id": credential(id), "client_secret": credential(secret)]
            case let .token(token):
                destination["cf_access_token"] = try credential(token)
            }
        }
        let endpoints: [[String: Any]] = endpoint.isEmpty ? discovered : [destination]
        let profile: [String: Any] = ["name": name, "key": key, "endpoint": endpoints]
        let data = try JSONSerialization.data(withJSONObject: profile, options: .sortedKeys)
        return String(decoding: data, as: UTF8.self)
    }

    static func validName(_ name: String) -> Bool {
        (1...48).contains(name.utf8.count) && name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    func save() throws {
        guard Self.validName(name)
        else { throw SylphyError("Use 1–48 lowercase letters, digits or hyphens for the node name.") }
        if !key.isEmpty || !endpoint.isEmpty {
            guard key.utf8.count == 64, key.allSatisfy(\.isHexDigit) else { throw SylphyError("Enter a 64-digit hexadecimal network key.") }
        }
        if !endpoint.isEmpty {
            guard let parts = URLComponents(string: socketEndpoint), ["ws", "wss"].contains(parts.scheme),
                  parts.host?.isEmpty == false, parts.user == nil, parts.password == nil, parts.fragment == nil,
                  (1...65535).contains(parts.port ?? 80), !endpoint.contains(where: \.isWhitespace)
            else { throw SylphyError("Enter a ws:// or wss:// endpoint without embedded credentials.") }
        }
        _ = try configuration()
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(self),
                                        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(Self.query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query.merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SylphyError("Unable to save Sylphy settings in Keychain.") }
    }
}

/// Lives only for the duration of one search, inspection or transfer.
final class SylphySession {
    struct Entry: Decodable, Sendable, Identifiable {
        let path: String
        let folder: Bool
        let size: UInt64
        let index: Int?
        var id: String { path }
    }

    // Sylphy's synchronous RPCs wait for its own network thread. Keep that
    // work off Swift's cooperative pool while preserving task cancellation.
    final class RequestQueue: TaskExecutor {
        func enqueue(_ job: consuming ExecutorJob) {
            let pending = UnownedJob(job)
            DispatchQueue.global(qos: .utility).async(qos: .utility, flags: .enforceQoS) {
                pending.runSynchronously(on: self.asUnownedTaskExecutor())
            }
        }
    }
    static let queue = RequestQueue()
    private let handle: OpaquePointer

    init() async throws {
        let settings = try SylphySettings.load()
        guard !settings.key.isEmpty else { throw SylphyError("Set up Sylphy in Settings › Network first.") }
        let discovered = settings.endpoint.isEmpty ? try await SylphyDiscovery().endpoints(excluding: settings.name) : []
        let config = try settings.configuration(discovered: discovered)
        var session: OpaquePointer?
        try Self.check(shiori_syl_open(config, { Task.isCancelled }, &session))
        guard let session else { throw CocoaError(.fileReadUnknown) }
        handle = session
    }

    deinit { shiori_syl_close(handle) }

    private static func check(_ error: UnsafeMutablePointer<CChar>?) throws {
        if let error {
            defer { shiori_syl_free(error) }
            try Task.checkCancellation()
            throw SylphyError(String(cString: error))
        }
    }

    @concurrent static func find(_ name: String) async throws -> [Entry] {
        try await withTaskExecutorPreference(queue) {
            try await SylphySession().list(name, find: true)
        }
    }

    func list(_ query: String, find: Bool = false) throws -> [Entry] {
        try Task.checkCancellation()
        guard !query.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
        var output: UnsafeMutablePointer<CChar>?
        try Self.check(shiori_syl_list(handle, query, find, &output))
        guard let output else { throw CocoaError(.fileReadUnknown) }
        defer { shiori_syl_free(output) }
        return try JSONDecoder().decode([Entry].self, from: Data(bytes: output, count: strlen(output)))
    }

    func read(index: Int, offset: UInt64, count: Int) throws -> Data {
        try Task.checkCancellation()
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            try Self.check(shiori_syl_read(handle, index, offset, count, buffer.bindMemory(to: UInt8.self).baseAddress))
        }
        return data
    }

    func checksum(index: Int) throws -> Data {
        var data = Data(count: 32)
        try data.withUnsafeMutableBytes { buffer in
            try Self.check(shiori_syl_checksum(handle, index, buffer.bindMemory(to: UInt8.self).baseAddress))
        }
        return data
    }

    /// Coalesce the small reads in ZIP headers and the central directory.
    func archive(index: Int, size: UInt64) throws -> ZipExtractor.Archive {
        guard let size = Int(exactly: size) else { throw ZipExtractor.Error.corrupt }
        var start = 0
        var block = Data()
        return ZipExtractor.Archive(count: size) { offset, count in
            if offset < start || offset + count > start + block.count {
                block = try self.read(index: index, offset: UInt64(offset), count: min(size - offset, max(65536, count)))
                start = offset
            }
            return block[(offset - start) ..< (offset - start + count)]
        }
    }
}
#endif
