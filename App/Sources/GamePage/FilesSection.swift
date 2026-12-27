// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI
import UIKit

/// Files and storage: how much room the game takes, where its folder is, opening it in
/// Files, browsing archives, updating from the source and verifying the local copy.
struct FilesSection: View {
    let game: LibraryGame
    let record: GameRecord
    let model: GamePageModel
    @Environment(GameLibrary.self) private var games
    @Environment(SourceLibrary.self) private var sources
    @Environment(EngineScanStore.self) private var scans

    private var appID: UInt32 { game.appID }
    private var folder: URL { games.folder(appID: appID, name: game.name) }

    var body: some View {
        GamePageSection(title: "Files & Storage",
                        footer: "The base folder holds the original files. Your changes go in patch.") {
            GamePageValueRow(title: "On this \(UIDevice.current.localizedModel)",
                             value: record.sizeBytes.formatted(.byteCount(style: .file)))
            GamePageValueRow(title: "Downloaded", value: record.installedAt.formatted(date: .abbreviated, time: .omitted))
            GamePageRow {
                VStack(alignment: .leading, spacing: 2) {
                    Button("Open in Files", systemImage: "folder", action: openFolder)
                    Text("On My \(UIDevice.current.localizedModel) › Shiori › Games › \(folder.lastPathComponent)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if record.engine?.engine == "artemis" {
                GamePageRow {
                    Button("Browse Archives", systemImage: "archivebox", action: browseArchives)
                }
            }
            GamePageRow {
                VStack(alignment: .leading, spacing: 5) {
                    let linked = sources.source(appID)?.location.isLocal == false
                    Button("Update", systemImage: "arrow.triangle.2.circlepath") {
                        games.update(appID: appID, scans: scans)
                    }
                    .disabled(!linked || games.runningGameAppID == appID || games.launchPhase(for: appID) != nil)
                    if case let .updating(progress) = games.status(for: appID) {
                        ProgressView(value: progress.phase == .downloading ? progress.fraction : nil) {
                            Text(progress.phase == .preparing ? "Reading source…" : "Updating files…")
                                .font(.footnote)
                        }
                    } else if !linked {
                        Text("Relink this game in Settings › Game Sources to update it.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if let result = games.updateResults[appID] {
                        switch result {
                        case .completed(let count):
                            Text(count == 0 ? "Already up to date" : "Updated \(count) file\(count == 1 ? "" : "s")")
                                .font(.footnote).foregroundStyle(.teal)
                        case .failed(let message):
                            Text("Update failed. \(message)").font(.footnote).foregroundStyle(.red)
                        }
                    } else {
                        Text("Copies new, changed, and missing files from the linked source. Keeps extra files, patches, and saves.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            GamePageRow {
                Button("Verify Files", systemImage: "checkmark.shield", action: verify)
                    .disabled(isVerifying)
            }
            if let report = games.verifyReports[appID] {
                GamePageRow {
                    VerifyReportView(report: report, patchCount: model.patchFiles.count)
                }
            }
            GamePageRow {
                Button("Delete Download", systemImage: "trash", role: .destructive, action: delete)
            }
        }
        .disabled(games.stage(for: appID) == .updating)
    }

    private var isVerifying: Bool {
        if case .verifying = games.status(for: appID) { true } else { false }
    }

    private func openFolder() { openInFiles(folder) }
    private func browseArchives() { model.browsingArchives = true }
    private func verify() { games.verify(appID: appID) }
    private func delete() { model.confirmingDelete = true }
}
#endif
