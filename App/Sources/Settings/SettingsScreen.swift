// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

struct SettingsScreen: View {
    /// In the iPad's sidebar rather than a sheet: no Done button.
    var isTab = false
    @Environment(SourceLibrary.self) private var sources
    @Environment(\.dismiss) private var dismiss
    @State private var metalFX = ShioriKrkrGameViewController.upscalingEnabled

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        SourcesView()
                    } label: {
                        Label("Game Sources", systemImage: "folder")
                            .badge(sources.library.count)
                    }
                }
                Section("Network") {
                    NavigationLink {
                        SylphySettingsView()
                    } label: {
                        Label("Sylphy", systemImage: "network")
                    }
                }
                SaveFolderSection()
                SettingsStorageSection()
                Section {
                    NavigationLink {
                        CollectionsScreen()
                    } label: {
                        Label("Collections", systemImage: "square.stack")
                    }
                }
                Section {
                    Toggle(isOn: $metalFX) {
                        Label("MetalFX Upscaling", systemImage: "sparkles.tv")
                    }
                    LabeledContent("Ren'Py Versions", value: RenPyEngine.runtimeVersion)
                } header: {
                    Text("Engines")
                } footer: {
                    Text("Sharpens KiriKiri games drawn at 720p. Applies the next time a game starts.")
                }
                if sources.library.contains(where: { !$0.isFilesGame }) || PlayerReports.shared.isSharing {
                    Section {
                        Toggle(isOn: Binding(get: { PlayerReports.shared.isSharing }, set: { PlayerReports.shared.isSharing = $0 })) {
                            Label("Share Compatibility Data", systemImage: "chart.bar")
                        }
                    } footer: {
                        Text("Shares play time, unexpected exits and ratings for games from earlier versions, along with device model and iOS version. Games added from Files are excluded.")
                    }
                }
                SettingsAboutSection()
            }
            .navigationTitle("Settings")
            .toolbar {
                if !isTab {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: close)
                    }
                }
            }
            .onChange(of: metalFX) { _, on in ShioriKrkrGameViewController.upscalingEnabled = on }
        }
    }

    private func close() { dismiss() }

}
#endif
