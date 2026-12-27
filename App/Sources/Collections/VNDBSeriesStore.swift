// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "com.owencramer.vnhub", category: "collections")

/// The user selects VNDB entries in Find Metadata. Fetch their relations in batches,
/// keeping the results for a month so collection suggestions also work offline.
@MainActor @Observable
final class VNDBSeriesStore {
    private(set) var links: VNDBLinks

    private static let batchSize = 25
    private static let foundAge: TimeInterval = 30 * 86_400

    private static var cacheURL: URL { URL.shioriSupport.appendingPathComponent("vndb-series.json") }

    init() {
        links = (try? Data(contentsOf: Self.cacheURL)).flatMap { try? JSONDecoder().decode(VNDBLinks.self, from: $0) } ?? VNDBLinks()
    }

    func refresh(ids: [UInt32: String]) async {
        links.vns = Dictionary(uniqueKeysWithValues: ids.map { (String($0.key), [$0.value]) })
        let now = Date.now
        let due = Set(ids.values).filter { vn in
            links.vnChecked[vn].map { now.timeIntervalSince($0) > Self.foundAge } ?? true
        }
        do {
            for batch in due.sorted().chunked(Self.batchSize) {
                for entry in try await entries(batch) {
                    links.relations[entry.id] = entry.relations
                    links.released[entry.id] = entry.released
                    links.vnChecked[entry.id] = now
                }
            }
        } catch {
            log.notice("VNDB lookup stopped: \(String(describing: error), privacy: .public)")
        }
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(links).write(to: Self.cacheURL, options: .atomic)
    }

    // MARK: - Kana API

    private struct EntryPage: Decodable {
        struct Entry: Decodable {
            struct Relation: Decodable { var id: String; var relation: String; var relation_official: Bool }
            var id: String
            var released: String?
            var relations: [Relation]
        }
        var results: [Entry]
    }

    private func entries(_ ids: [String]) async throws -> [(id: String, released: String?, relations: [VNDBLinks.Relation])] {
        let filters = Self.anyOf(ids.map { ["id", "=", $0] as [Any] })
        // Leave a second between batches.
        try await Task.sleep(for: .seconds(1))
        let result: EntryPage = try await MetadataProvider.post(MetadataProvider.vnEndpoint, [
            "filters": filters, "results": Self.batchSize,
            "fields": "released,relations.id,relations.relation,relations.relation_official",
        ])
        return result.results.map { entry in
            (entry.id, entry.released, entry.relations.map { .init(id: $0.id, relation: $0.relation, official: $0.relation_official) })
        }
    }

    private static func anyOf(_ filters: [[Any]]) -> [Any] {
        filters.count == 1 ? filters[0] : ["or"] + filters
    }
}

private extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0 ..< Swift.min($0 + size, count)]) }
    }
}
