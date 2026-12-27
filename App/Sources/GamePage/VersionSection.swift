// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import SwiftUI

/// The source, metadata and detected engine.
struct VersionSection: View {
    let game: LibraryGame
    let model: GamePageModel
    @Environment(GameLibrary.self) private var games
    @Environment(SourceLibrary.self) private var sources
    @Environment(EngineScanStore.self) private var engineScans
    @State private var phoneLayout = false
    /// Whether Shiori's KiriKiri engine can open this game (its archives' encryption).
    @State private var kirikiriOpens = true

    private var appID: UInt32 { game.appID }
    private var record: GameRecord? {
        games.record(for: appID)
    }

    /// The engine: the downloaded game's, else the source scan.
    private var engine: EngineMatch? { record?.engine ?? engineScans.result(for: appID)?.engine }
    /// "Python 3" for Ren'Py games (which runtime they get).
    private var python: String? { record?.engine?.details["python"].map { "Python \($0)" } }

    /// Before download: the uncompressed size from the scan.
    private var downloadSize: UInt64? {
        if let size = engineScans.result(for: appID)?.installSize, size > 0 { return size }
        return game.estimatedSize
    }
    private var engineKnown: Bool { record != nil || engineScans.result(for: appID).map { $0.error == nil } == true }

    var body: some View {
        GamePageSection(title: "Source & Engine") {
            if let source = sources.source(appID) {
                GamePageValueRow(title: "Source", value: source.location.label)
            }
            if let developer = game.developer { GamePageValueRow(title: "Developer", value: developer) }
            if let publisher = game.publisher { GamePageValueRow(title: "Publisher", value: publisher) }
            if let date = game.releaseDate {
                GamePageValueRow(title: "Released", value: date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt)))
            }
            GamePageRow {
                Button("Find Metadata…", systemImage: "text.magnifyingglass") { model.choosingMetadata = true }
            }
            if engineKnown {
                let playability = Playability(engine, appID: appID)
                GamePageValueRow(
                    title: "Engine",
                    value: GameText.engine(engine),
                    detail: playability == .playable ? python : GameText.playability(playability, engine: engine, appID: appID),
                    valueStyle: playability == .playable ? nil : .orange
                )
            }
            if record == nil, let size = downloadSize {
                GamePageValueRow(title: "Download size", value: size.formatted(.byteCount(style: .file)))
            }
            if record?.engine?.engine == "artemis" {
                // Artemis reads keyboard, mouse and touch only. (KiriKiri games take a
                // controller as their keyboard: see ShioriKrkrGameViewController.)
                GamePageValueRow(title: "Controls", value: "Touch, keyboard and mouse")
            }
            if record?.engine?.engine == "kirikiri", !kirikiriOpens {
                GamePageValueRow(title: "Plays", value: "Not yet", detail: ShioriKrkrRuntime.unsupportedMessage,
                                 valueStyle: .orange)
            }
            if record?.engine?.engine == RenPyEngine.id {
                GamePageRow {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(isOn: $phoneLayout) { Label("Phone Layout", systemImage: "iphone") }
                        Text("Uses the game's phone screens, if it has them.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if record == nil {
                GamePageRow {
                    Button("Check Engine Again", systemImage: "magnifyingglass", action: checkEngine)
                        .disabled(engineScans.scanning == appID)
                }
            }
        }
        .onAppear(perform: load)
        .task(id: record?.name) {
            guard record?.engine?.engine == "kirikiri", let name = record?.name else { return }
            kirikiriOpens = ShioriKrkrRuntime.canOpen(gameFolder: games.folder(appID: appID, name: name), appID: appID)
        }
        .onChange(of: phoneLayout) { _, on in if on != model.phoneLayout { model.setPhoneLayout(on) } }
    }

    private func load() {
        phoneLayout = model.phoneLayout
    }

    private func checkEngine() { engineScans.scan([appID], force: true) }
}
#endif
