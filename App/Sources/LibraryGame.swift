// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Foundation

/// The library and collections use a stable local ID even when metadata changes.
struct LibraryGame: Codable, Hashable, Identifiable, Sendable {
    var appID: UInt32
    var name: String
    var isVisualNovel: Bool
    var capsule: URL?
    var capsuleLarge: URL?
    var hero: URL?
    var logo: URL?
    var header: URL?
    var estimatedSize: UInt64?
    var developer: String?
    var publisher: String?
    var franchise: String?
    var releaseDate: Date?

    var vndbID: String?
    var bangumiID: Int?

    var id: UInt32 { appID }
    var isFilesGame: Bool { appID >= 0x8000_0000 }
}
