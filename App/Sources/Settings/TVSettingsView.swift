// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(tvOS)
// Apple TV's Settings, a sheet over its library. iPhone and iPad have `SettingsScreen`.
import SwiftUI

/// Storage on Apple TV.
struct SettingsView: View {
    @Environment(GameLibrary.self) private var games
    @Environment(\.dismiss) private var dismiss

    private var installed: [GameRecord] {
        games.installedRecords.values
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var freeSpace: Int64? {
        #if os(tvOS)
        (try? URL.cachesDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
        #else
        (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(installed, id: \.appID) { record in
                        LabeledContent(record.name, value: record.sizeBytes.formatted(.byteCount(style: .file)))
                    }
                    LabeledContent("Total", value: installed.reduce(0) { $0 + $1.sizeBytes }.formatted(.byteCount(style: .file)))
                        .bold()
                    if let freeSpace {
                        LabeledContent("Free on this \(UIDevice.current.localizedModel)", value: freeSpace.formatted(.byteCount(style: .file)))
                    }
                } header: {
                    Text("Storage")
                } footer: {
                    Text("tvOS may clear downloaded games when it needs space.")
                }

                Section {
                    LabeledContent("Ren'Py runtime", value: RenPyEngine.runtimeVersion)
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
                }
            }
            .navigationTitle("Settings")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
#endif
