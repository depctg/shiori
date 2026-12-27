// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// Search results fill the library's existing fields. Neither provider owns the local ID,
/// source, size, installed files or engine detection.
struct MetadataMatch: Identifiable {
    let id: String
    let title: String
    let cover: URL?
    let released: String?
    let developer: String?
    var publisher: String?
    var vndbID: String?
    var bangumiID: Int?

    func apply(to game: inout LibraryGame) {
        game.name = title
        if let cover {
            game.capsule = cover
            game.capsuleLarge = cover
            game.header = cover
            game.hero = cover
        }
        if let developer { game.developer = developer }
        if let publisher { game.publisher = publisher }
        if let released, released.count == 10, let date = VNDBLinks.date(released) { game.releaseDate = date }
        if let vndbID { game.vndbID = vndbID }
        if let bangumiID { game.bangumiID = bangumiID }
    }
}

enum MetadataProvider: String, CaseIterable {
    case vndb = "VNDB"
    case bangumi = "Bangumi"

    static let vnEndpoint = "https://api.vndb.org/kana/vn"

    func search(_ title: String) async throws -> [MetadataMatch] {
        switch self {
        case .vndb:
            let page: VNPage = try await Self.post(Self.vnEndpoint, [
                "filters": ["search", "=", title], "sort": "searchrank",
                "fields": "title,image.url,image.sexual,released,developers.name",
                "results": 15,
            ])
            return page.results.map { entry in
                let cover = (entry.image?.sexual ?? 0) < 1 ? entry.image?.url : nil
                return MetadataMatch(id: entry.id, title: entry.title, cover: cover, released: entry.released,
                                     developer: entry.developers.first?.name, vndbID: entry.id)
            }
        case .bangumi:
            let page: SubjectPage = try await Self.post("https://api.bgm.tv/v0/search/subjects?limit=15", [
                "keyword": title, "filter": ["type": [4]],
            ])
            return page.data.map { entry in
                let title = entry.name.isEmpty ? entry.name_cn : entry.name
                return MetadataMatch(id: String(entry.id), title: title, cover: entry.images?.large, released: entry.date,
                                     developer: entry.field("开发"), publisher: entry.field("发行"), bangumiID: entry.id)
            }
        }
    }

    private struct VNPage: Decodable {
        struct VN: Decodable {
            struct Cover: Decodable { let url: URL; let sexual: Double? }
            struct Developer: Decodable { let name: String }
            let id: String
            let title: String
            let released: String?
            let image: Cover?
            let developers: [Developer]
        }
        let results: [VN]
    }

    private struct SubjectPage: Decodable {
        struct Subject: Decodable {
            struct Images: Decodable { let large: URL? }
            struct Field: Decodable {
                let key: String
                let value: String?
                enum CodingKeys: CodingKey { case key, value }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    key = try container.decode(String.self, forKey: .key)
                    // Bangumi uses either plain text or a list of named values.
                    struct Part: Decodable { var v: String }
                    value = (try? container.decode(String.self, forKey: .value))
                        ?? (try? container.decode([Part].self, forKey: .value).first?.v)
                }
            }
            let id: Int
            let name: String
            let name_cn: String
            let images: Images?
            let date: String?
            let infobox: [Field]?

            func field(_ key: String) -> String? { infobox?.first { $0.key == key }?.value }
        }
        let data: [Subject]
    }

    static func post<T: Decodable>(_ endpoint: String, _ body: [String: Any]) async throws -> T {
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        request.setValue("depctg/shiori/\(version) (https://github.com/depctg/shiori)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
