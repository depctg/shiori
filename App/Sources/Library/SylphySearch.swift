// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

struct SylphySearch: View {
    let replacing: UInt32?
    @Environment(SourceLibrary.self) private var sources
    @Environment(EngineScanStore.self) private var scans
    @Environment(LibraryCuration.self) private var curation
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matches: [SylphySession.Entry] = []
    @State private var message: String?
    @State private var operation: Task<Void, Never>?
    @State private var checking: String?

    var body: some View {
        List {
            Section {
                TextField("ZIP or folder name", text: $query)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit(find)
                Button("Find", systemImage: "magnifyingglass", action: find)
                    .disabled(name.isEmpty)
                NavigationLink("Sylphy Settings") { SylphySettingsView() }
            } footer: {
                Text("Search by part of a name. Use * for a wildcard. Names are case-sensitive.")
            }
            if operation != nil {
                ProgressView(checking.map { "Checking \($0)…" } ?? "Searching…")
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            ForEach(matches) { match in
                Button {
                    select(match)
                } label: {
                    Label {
                        VStack(alignment: .leading) {
                            Text((match.path as NSString).lastPathComponent)
                            Text(match.path).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: match.folder ? "folder" : "doc.zipper")
                    }
                }
            }
        }
        .disabled(operation != nil)
        .navigationTitle("Find on Sylphy")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { operation?.cancel() }
    }

    private var name: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func find() {
        guard operation == nil, !name.isEmpty else { return }
        message = nil
        matches = []
        operation = Task {
            defer { operation = nil }
            do {
                matches = try await SylphySession.find(name)
                if matches.isEmpty { message = "No matching ZIPs or folders." }
            } catch { message = error.localizedDescription }
        }
    }

    private func select(_ match: SylphySession.Entry) {
        message = nil
        checking = match.path
        operation = Task {
            defer { operation = nil; checking = nil }
            do {
                let id = try await scans.add(.sylphy(path: match.path), replacing: replacing)
                if let game = sources.source(id)?.game, !curation.isVisualNovel(game) { curation.add(game) }
                dismiss()
            } catch { message = error.localizedDescription }
        }
    }
}
#endif
