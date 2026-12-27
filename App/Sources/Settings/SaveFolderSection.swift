// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI
import UniformTypeIdentifiers

struct SaveFolderSection: View {
    @Environment(GameLibrary.self) private var games
    @AppStorage(SaveSync.folderKey) private var selection: Data?
    @State private var picking = false
    @State private var failure: String?

    var body: some View {
        Section {
            if let selection, let folder = try? JSONDecoder().decode(SaveSync.Folder.self, from: selection) {
                LabeledContent("Folder", value: folder.name)
            }
            Button(selection == nil ? "Choose Save Folder…" : "Change Save Folder…", systemImage: "folder") {
                picking = true
            }
            if selection != nil {
                Button("Use Default Location") {
                    selection = nil
                    Task { await games.syncAllSaves() }
                }
            }
        } header: {
            Text("Save Sync")
        } footer: {
            Text("Choose the same folder in iCloud Drive on each device. Shiori syncs enabled games in Shiori/Saves inside that folder. Changing folders keeps the previous copies.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            Task {
                do {
                    selection = try await SaveSync.selectFolder(result.get())
                    await games.syncAllSaves()
                } catch { failure = error.localizedDescription }
            }
        }
        .alert("Couldn’t Use Folder", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }
}
#endif
