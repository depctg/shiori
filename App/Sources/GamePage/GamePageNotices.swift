// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

/// The top of the page's content, only when there's something to say: download progress,
/// why the game won't play, what its engine is before download.
struct GamePageNotices: View {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(GameLibrary.self) private var games
    @Environment(EngineScanStore.self) private var engineScans

    private var appID: UInt32 { game.appID }

    var body: some View {
        let stage = games.stage(for: appID)
        DownloadStatusPanel(appID: appID)
        if stage == .installed, let blocker = games.playBlocker(appID: appID) {
            GamePageCallout(title: "Not playable", systemImage: "info.circle", tint: .orange, message: blocker)
        }
        if stage == .notInstalled {
            if let scan = engineScans.result(for: appID) {
                if let error = scan.error {
                    GamePageCallout(title: "Couldn't check the engine", systemImage: "questionmark.circle", message: error)
                } else {
                    let playability = Playability(scan.engine, appID: appID)
                    if playability == .playable {
                        GamePageCallout(title: "Plays in Shiori", systemImage: "checkmark.circle.fill", tint: .green,
                                        message: engineLine(scan))
                    } else {
                        GamePageCallout(title: "Doesn't play in Shiori", systemImage: "exclamationmark.triangle", tint: .orange,
                                        message: "\(engineLine(scan)). \(GameText.playability(playability, engine: scan.engine, appID: appID))")
                    }
                }
            } else if engineScans.scanning == appID {
                GamePageCallout(title: "Checking the engine…", systemImage: "magnifyingglass")
            }
        }
    }

    /// "Ren'Py 7.4.11 · 803.7 MB", what the files say before download.
    private func engineLine(_ scan: EngineScanResult) -> String {
        var engine = GameText.engine(scan.engine)
        if OnlineGames.contains(appID) { engine = scan.engine == nil ? OnlineGames.badge : "\(OnlineGames.badge) · \(engine)" }
        return scan.installSize > 0 ? "\(engine) · \(scan.installSize.formatted(.byteCount(style: .file)))" : engine
    }
}
#endif
