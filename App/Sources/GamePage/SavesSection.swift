// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

/// Your progress: when you last played or saved, how many saves there are, and where they
/// sync between devices, with Sync Now.
struct SavesSection: View {
    let game: LibraryGame
    let record: GameRecord
    @Environment(GameLibrary.self) private var games
    @State private var iCloud = false
    @State private var syncRequested = false
    @State private var confirmingErase = false
    @State private var erasing = false
    @State private var eraseError: String?

    private var appID: UInt32 { game.appID }
    private var history: PlayHistory { .shared }
    private var syncing: Bool { games.saveSync[appID] == .syncing }

    var body: some View {
        GamePageSection(title: "Saves", footer: footer) {
            lastPlayedRow
            saveCountRow
            GamePageRow {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle(isOn: $iCloud) { Label("Sync Saves", systemImage: "arrow.triangle.2.circlepath.icloud") }
                    if iCloud {
                        Text(GameText.sync(games.saveSync[appID]))
                            .font(.footnote)
                            .foregroundStyle(syncColour(games.saveSync[appID]))
                    }
                }
            }
            GamePageRow {
                Button(action: syncNow) {
                    HStack {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if syncRequested && syncing { ProgressView() }
                    }
                    .contentShape(.rect)
                }
                .disabled(syncing)
            }
            GamePageRow {
                Button(role: .destructive) { confirmingErase = true } label: {
                    HStack {
                        Label("Erase Saves", systemImage: "trash")
                        Spacer()
                        if erasing { ProgressView() }
                    }
                    .contentShape(.rect)
                }
                .disabled(syncing || erasing || games.runningGameAppID == appID)
            }
        }
        .confirmationDialog("Erase saves for \(game.name)?", isPresented: $confirmingErase, titleVisibility: .visible) {
            Button("Erase Saves", role: .destructive, action: erase)
        } message: {
            Text(eraseMessage)
        }
        .alert("Couldn't Erase Saves", isPresented: Binding(get: { eraseError != nil }, set: { if !$0 { eraseError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(eraseError ?? "")
        }
        .onAppear(perform: loadToggles)
        .onChange(of: iCloud) { _, on in setICloud(on) }
        .onChange(of: syncing) { _, now in if !now { syncRequested = false; refreshSaves() } }
        .task(id: appID) { refreshSaves() }
    }

    /// Only once there's something to say (a launch from Shiori or a save).
    @ViewBuilder private var lastPlayedRow: some View {
        if let activity = history.lastActivity(appID) {
            GamePageValueRow(title: activity.kind == .saved ? "Last saved" : "Last played",
                             value: activity.date.formatted(.relative(presentation: .named)))
        }
    }

    private var saveCountRow: some View {
        let slots = history.saves[appID]?.slots ?? 0
        return GamePageValueRow(title: "Saves", value: slots == 0 ? "None yet" : slots.formatted())
    }

    private var footer: String {
        "If two devices change the same save, the older copy goes to saves/conflicts."
    }

    private func syncColour(_ state: GameLibrary.SaveSyncState?) -> Color {
        switch state {
        case .failed: .red
        case .unavailable: .orange
        default: .secondary
        }
    }

    private func loadToggles() {
        iCloud = games.isCloudSaveEnabled(appID)
    }

    /// Only a change the player made: loading the toggles mustn't start a sync.
    private func setICloud(_ on: Bool) {
        if on != games.isCloudSaveEnabled(appID) { games.setCloudSave(appID, enabled: on) }
    }

    private var eraseMessage: String {
        "Saves, settings and read text are erased here, in the sync folder and on your other devices."
    }

    private func erase() {
        erasing = true
        Task {
            do { try await games.eraseSaves(appID: appID) } catch { eraseError = error.localizedDescription }
            erasing = false
            refreshSaves()
        }
    }

    private func syncNow() {
        syncRequested = true
        Task { await games.syncAllSaveLocations(appID: appID) }
    }

    private func refreshSaves() {
        let folder = games.folder(appID: appID, name: game.name)
        let engine = record.engine?.engine
        Task { await history.refreshSaves(appID: appID, folder: folder, engine: engine) }
    }
}
#endif
