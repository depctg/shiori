// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

struct GamePageDialogs: ViewModifier {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(SourceLibrary.self) private var sources
    @Environment(GameLibrary.self) private var games
    @Environment(PatchInstaller.self) private var patchInstaller

    private var folder: URL { games.folder(appID: game.appID, name: game.name) }

    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .confirmationDialog("Remove all patches?", isPresented: $model.confirmingRemovePatches, titleVisibility: .visible) {
                Button("Remove \(model.patchFiles.count) Patch Files", role: .destructive, action: removePatches)
            } message: {
                Text("Saves are kept.")
            }
            .confirmationDialog("Delete \(game.name)?", isPresented: $model.confirmingDelete, titleVisibility: .visible) {
                Button("Delete Game Files and Saves", role: .destructive, action: delete)
            } message: {
                if sources.source(game.id)?.location.isLocal == true {
                    Text("This removes the game from your library and deletes its local files, patches and saves.")
                } else {
                    Text("This deletes the local files, patches and saves. The original in Files stays linked.")
                }
            }
    }

    private func removePatches() { model.removeAllPatches(folder: folder, installer: patchInstaller) }

    private func delete() { games.delete(appID: game.appID, name: game.name) }
}
#endif
