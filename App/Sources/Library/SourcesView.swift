// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// The same source list opens from the library's + button and Settings.
struct SourcesView: View {
    var isSheet = false
    @Environment(SourceLibrary.self) private var sources
    @Environment(GameLibrary.self) private var games
    @Environment(EngineScanStore.self) private var scans
    @Environment(LibraryCuration.self) private var curation
    @Environment(\.dismiss) private var dismiss
    @State private var checking: String?
    @State private var picking = false
    @State private var type: UTType = .zip
    @State private var replacing: UInt32?
    @State private var metadata: LibraryGame?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Button("Add ZIP Files", systemImage: "doc.zipper") { pick(.zip) }
                Button("Add Folders", systemImage: "folder.badge.plus") { pick(.folder) }
                if let checking { ProgressView("Checking \(checking)…") }
            } header: {
                Text("Files")
            } footer: {
                Text("Select one ZIP or folder per game. Download keeps the link to Files. Move makes the installed copy the source and leaves the original in Files.")
            }
            if !sources.entries.isEmpty {
                Section("Game Sources") {
                    ForEach(sources.entries) { source in
                        HStack {
                            Image(systemName: source.location.symbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.game.name).font(.headline)
                                Text(source.location.label).font(.caption).foregroundStyle(.secondary)
                                if scans.scanning == source.id || scans.queue.contains(source.id) {
                                    Text("Checking engine…").font(.caption)
                                } else if let scan = scans.result(for: source.id), let error = scan.error {
                                    Text(error).font(.caption).foregroundStyle(.orange)
                                } else {
                                    Text(GameText.engine(games.record(for: source.id)?.engine ?? scans.result(for: source.id)?.engine))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            actions(source)
                        }
                    }
                }
            }
        }
        .disabled(checking != nil)
        .navigationTitle("Game Sources")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [type], allowsMultipleSelection: replacing == nil) { result in
            Task {
                defer { checking = nil }
                do {
                    var errors: [String] = []
                    for url in try result.get() {
                        checking = url.lastPathComponent
                        do {
                            let id = try await scans.add(url, replacing: replacing)
                            if let game = sources.source(id)?.game, !curation.isVisualNovel(game) { curation.add(game) }
                        } catch { errors.append("\(url.lastPathComponent) – \(error.localizedDescription)") }
                    }
                    if !errors.isEmpty { error = errors.joined(separator: "\n") }
                } catch { self.error = error.localizedDescription }
            }
        }
        .sheet(item: $metadata) { MetadataPicker(game: $0) }
        .alert("Couldn't Update Sources", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func pick(_ type: UTType, replacing id: UInt32? = nil) {
        self.type = type
        replacing = id
        picking = true
    }

    private func actions(_ source: GameSource) -> some View {
        let game = source.game
        let stage = games.stage(for: game.id)
        return Menu {
            Button("Find Metadata…", systemImage: "text.magnifyingglass") { metadata = game }
            if !curation.isVisualNovel(game) {
                Button("Show in Visual Novels", systemImage: "eye") { curation.add(game) }
            }
            if stage == .notInstalled {
                Button("Download", systemImage: "arrow.down.circle") { games.download(game) }
                Button("Move to This Device", systemImage: "internaldrive") { games.download(game, move: true) }
            }
            Button("Check Engine Again", systemImage: "magnifyingglass") { scans.scan([game.id], force: true) }
            if [.notInstalled, .paused, .failed, .installed].contains(stage) {
                Menu("Relink Source", systemImage: "link") {
                    Button("ZIP File") { pick(.zip, replacing: game.id) }
                    Button("Folder") { pick(.folder, replacing: game.id) }
                }
            }
            if stage == .notInstalled {
                Button("Remove Source", systemImage: "trash", role: .destructive) {
                    do { try sources.remove(game.id) } catch { self.error = error.localizedDescription }
                }
            } else if stage == .installed, !source.location.isLocal {
                Button("Use Local Copy", systemImage: "internaldrive") {
                    var local = source
                    local.location = .local(folder: games.folder(appID: game.id, name: game.name).lastPathComponent)
                    do { try sources.update(local) } catch { self.error = error.localizedDescription }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
        }
        .accessibilityLabel("Options for \(game.name)")
    }
}
#endif
