// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

/// Under the hero: the state's main action across the width, Sync Now once downloaded,
/// and More, on Liquid Glass (controls floating over the art, as on Home), all one size.
struct GamePageActionRow: View {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(GameLibrary.self) private var games

    private var isInstalled: Bool {
        games.stage(for: game.appID) == .installed
    }

    var body: some View {
        VStack(spacing: 8) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    PrimaryGameButton(game: game, fillsWidth: true)
                    if isInstalled { SyncSavesButton(appID: game.appID) }
                    GamePageMoreMenu(game: game, model: model)
                }
            }
            .controlSize(.large)
        }
    }
}
#endif
