// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

/// What Home says with nothing to show.
struct HomePlaceholder: View {
    @Environment(SourceLibrary.self) private var sources

    @Environment(ShellModel.self) private var shell

    var body: some View {
        ContentUnavailableView {
            Label("Add Visual Novels", systemImage: "books.vertical")
        } description: {
            Text(sources.libraryError ?? "Choose a ZIP or folder for each game in Files. Shiori checks the engine before downloading.")
        } actions: {
            Button("Game Sources", systemImage: "folder.badge.plus", action: shell.addGame)
                .buttonStyle(.borderedProminent)
        }
    }
}
#endif
