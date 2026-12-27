// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

struct MetadataPicker: View {
    let game: LibraryGame
    @Environment(SourceLibrary.self) private var sources
    @Environment(\.dismiss) private var dismiss
    @State private var provider = MetadataProvider.vndb
    @State private var query: String
    @State private var matches: [MetadataMatch] = []
    @State private var searching = false
    @State private var message: String?

    init(game: LibraryGame) {
        self.game = game
        _query = State(initialValue: game.name)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Provider", selection: $provider) {
                        ForEach(MetadataProvider.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    TextField("Game title", text: $query)
                        .submitLabel(.search)
                        .onSubmit(search)
                    Button("Search \(provider.rawValue)", systemImage: "magnifyingglass", action: search)
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("Only the search text is sent to \(provider.rawValue). Choose a match to update this game’s title, artwork and release details.")
                }
                .disabled(searching)
                if searching { ProgressView("Searching…") }
                if let message { Text(message).foregroundStyle(.secondary) }
                ForEach(matches) { match in
                    Button {
                        apply(match)
                    } label: {
                        HStack(spacing: 12) {
                            RemoteImage(url: match.cover) { Color.secondary.opacity(0.2) }
                                .frame(width: 48, height: 68)
                                .clipShape(.rect(cornerRadius: 5))
                            VStack(alignment: .leading) {
                                Text(match.title).font(.headline)
                                Text([match.developer, match.released, match.id].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
            .onChange(of: provider) { matches = []; message = nil }
            .navigationTitle("Find Metadata")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func search() {
        let title = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !searching, !title.isEmpty else { return }
        searching = true
        message = nil
        matches = []
        Task {
            defer { searching = false }
            do {
                matches = try await provider.search(title)
                if matches.isEmpty { message = "No matches. Try another title or provider." }
            } catch { message = error.localizedDescription }
        }
    }

    private func apply(_ match: MetadataMatch) {
        guard var source = sources.source(game.id) else { return }
        match.apply(to: &source.game)
        do {
            try sources.update(source)
            dismiss()
        } catch { message = error.localizedDescription }
    }
}
#endif
