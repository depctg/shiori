// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import Kingfisher
import SwiftUI

@main
struct ShioriApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @State private var sources: SourceLibrary
    @State private var games: GameLibrary
    @State private var controllers = ControllerInput()
    @State private var curation = LibraryCuration()
    @State private var collections = LibraryCollections()
    @State private var engineScans: EngineScanStore
    @State private var compatibility = CompatibilityStore()
    @State private var patchList = PatchListStore()
    @State private var patchInstaller: PatchInstaller
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
        ScreenshotLibrary.prepare() // First: it moves Shiori's folders and synced settings aside.
        #endif
        #if os(tvOS)
        PressFilter.install()
        #endif
        #if os(iOS)
        WhatsNew.shared.checkAtLaunch() // Before the source list is written: tells an update from a first install.
        #endif
        SyncedPreferences.reload() // Loads (and migrates) the synced per-game choices now.
        // Other downloads (covers for the game runtime, metadata lookups) use URLCache.
        URLCache.shared = URLCache(memoryCapacity: 16 << 20, diskCapacity: 128 << 20)
        // Artwork: Kingfisher keeps decoded, downsampled images in memory and the originals
        // on disk, so scrolling the library doesn't decode art on the main thread again.
        let images = ImageCache.default
        images.memoryStorage.config.countLimit = 400
        images.memoryStorage.config.totalCostLimit = 150 << 20
        images.diskStorage.config.sizeLimit = 512 << 20
        images.diskStorage.config.expiration = .days(30)
        let sources = SourceLibrary()
        _sources = State(initialValue: sources)
        let games = GameLibrary(sources: sources)
        let patchInstaller = PatchInstaller()
        games.onInstalled = { [weak patchInstaller] appID, folder in patchInstaller?.installQueued(appID: appID, gameFolder: folder) }
        _patchInstaller = State(initialValue: patchInstaller)
        _games = State(initialValue: games)
        _engineScans = State(initialValue: EngineScanStore(sources: sources))
        #if DEBUG
        if ScreenshotLibrary.isOn { games.showScreenshotSync() }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(sources)
                .environment(games)
                .environment(controllers)
                .environment(curation)
                .environment(collections)
                .environment(engineScans)
                .environment(compatibility)
                .environment(patchList)
                .environment(patchInstaller)
                .task { if !Self.screenshotLibrary { await games.syncAllSaves() } }
                .task {
                    if sources.library.contains(where: { !$0.isFilesGame }) {
                        await compatibility.refresh()
                        await patchList.refresh()
                    }
                }
                #if os(iOS)
                // A game's clock left running last time: that session ended unexpectedly.
                .task { PlayerReports.shared.recoverUnfinishedSession() }
                #endif
                .task(id: visualNovelIDs) {
                    engineScans.scan(visualNovelIDs.filter { !games.isOnDevice($0) })
                }
                // Collections: suggested again whenever the games they're drawn from change, and
                // looked up on VNDB (cached) for the Visual Novels tab's games.
                .task(id: collectionInputs) {
                    collections.update(library: sources.library) { game in
                        curation.isVisualNovel(game) || games.isOnDevice(game.appID)
                    }
                }
                .task(id: vndbIDs) { await collections.refreshVNDB(ids: vndbIDs) }
            #if DEBUG || SHIORI_AUTOMATION
                .task(id: visualNovelIDs) { DebugAutomation.run(sources: sources, games: games, patches: patchInstaller) }
            #endif
        }
        .onChange(of: scenePhase) { old, phase in
            switch phase {
            case .background:
                shiori_renpy_did_enter_background()
                games.saveRunningGameForBackground()
                games.didEnterBackground()
            case .inactive where old == .active:
                shiori_renpy_will_resign_active()
            case .active:
                // Settings other devices changed through iCloud Keychain.
                curation.reload()
                collections.reload()
                PlayHistory.shared.reload()
                SyncedPreferences.reload()
                if old == .background { shiori_renpy_will_enter_foreground() }
                shiori_renpy_did_become_active()
                games.willEnterForeground()
            default: break
            }
        }
        #if os(iOS)
        .commands { ShioriCommands(games: games) }
        #endif
        #if os(visionOS)
        WindowGroup("Game", id: "game", for: UInt32.self) { $appID in
            if let appID {
                VisionGameWindow(appID: appID)
                    .environment(games)
            }
        }
        .defaultSize(width: 1120, height: 630)
        .restorationBehavior(.disabled)
        #endif
    }
}

extension ShioriApp {
    /// `-ShioriScreenshotLibrary` (debug): nothing syncs with iCloud.
    private static var screenshotLibrary: Bool {
        #if DEBUG
        ScreenshotLibrary.isOn
        #else
        false
        #endif
    }

    /// What Collections' suggestions are drawn from: the library metadata, the
    /// Visual Novels tab's choices and which games are downloaded.
    private var collectionInputs: CollectionInputs {
        CollectionInputs(library: sources.library, added: curation.added, hidden: curation.hidden,
                         downloaded: games.onDeviceAppIDs)
    }

    private var vndbIDs: [UInt32: String] {
        Dictionary(uniqueKeysWithValues: sources.library.compactMap { game in
            game.vndbID.map { (game.id, $0) }
        })
    }

    private var visualNovelIDs: [UInt32] {
        sources.library.filter { curation.isVisualNovel($0) }.map(\.appID)
    }
}

struct RootView: View {
    #if os(visionOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    #if os(iOS)
    private var reportQuestion: PlayerReports.Question? { PlayerReports.shared.question }
    #endif
    @Environment(SourceLibrary.self) private var sources
    @Environment(ControllerInput.self) private var controllers
    @Environment(GameLibrary.self) private var games

    private var missingFilesTitle: String {
        let names = games.missingFiles.values.sorted()
        return names.count == 1 ? "Download \(names[0]) Again?" : "Download \(names.count) Games Again?"
    }

    var body: some View {
        @Bindable var games = games
        content
            #if os(iOS)
            // Share Compatibility Data: a game's play time runs while it's open, and after half
            // an hour of it, one question.
            .onChange(of: games.runningGameAppID) { old, new in
                if let old { PlayerReports.shared.ended(appID: old) }
                if let new, let record = games.record(for: new) {
                    PlayerReports.shared.started(appID: new, name: record.name, engine: record.engine?.engine ?? "",
                                                 engineVersion: record.engine?.version)
                }
            }
            .alert(reportQuestion?.name ?? "", isPresented: Binding(get: { reportQuestion != nil },
                                                                     set: { if !$0, let q = reportQuestion { PlayerReports.shared.answer(nil, for: q.appID) } }),
                   presenting: reportQuestion) { question in
                ForEach(PlayerReports.Rating.allCases, id: \.self) { rating in
                    Button(rating.title) { PlayerReports.shared.answer(rating, for: question.appID) }
                }
                Button("Not Now", role: .cancel) { PlayerReports.shared.answer(nil, for: question.appID) }
            } message: { _ in
                Text("How did it play? Your answer goes to the compatibility list.")
            }
            #endif
            .alert("Couldn't start the game", isPresented: Binding(get: { games.launchFailure != nil }, set: { if !$0 { games.launchFailure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(games.launchFailure ?? "")
            }
            .alert(missingFilesTitle, isPresented: Binding(get: { !games.missingFiles.isEmpty }, set: { if !$0 { games.missingFiles = [:] } })) {
                Button("Download") { games.downloadMissingFiles() }
                Button("Not Now", role: .cancel) {}
            } message: {
                Text("Game files aren't included when an iPhone is restored or set up from another. Saves are kept.")
            }
            #if os(visionOS)
            .disabled(games.runningGameAppID != nil)
            .onChange(of: games.runningGameAppID, initial: true) { _, appID in
                if let appID { openWindow(id: "game", value: appID) }
            }
            #else
            .fullScreenCover(item: $games.artemisSession) { session in
                CoveredGame(art: session.cover) { firstFrame in
                    ArtemisGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.artemisSession = nil }
                        .ignoresSafeArea()
                }
            }
            #if !os(tvOS)
            // Siglus and KiriKiri aren't built for Apple TV yet (Phase 15).
            .fullScreenCover(item: $games.siglusSession) { session in
                CoveredGame(art: session.cover) { firstFrame in
                    SiglusGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.siglusSession = nil }
                        .ignoresSafeArea()
                }
            }
            #endif
            .fullScreenCover(item: $games.lucaSession) { session in
                CoveredGame(art: session.cover) { firstFrame in
                    LucaGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.lucaSession = nil }
                        .ignoresSafeArea()
                }
            }
            #if !os(tvOS)
            .fullScreenCover(item: $games.catSystemSession) { session in
                CoveredGame(art: session.cover) { firstFrame in
                    CatSystemGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.catSystemSession = nil }
                        .ignoresSafeArea()
                }
            }
            .fullScreenCover(item: $games.kirikiriSession) { session in
                CoveredGame(art: session.cover) { firstFrame in
                    // A game the engine can't open says so (ShioriKrkrRuntime.unsupportedMessage).
                    ShioriKrkrGameView(gameFolder: session.folder, onFirstFrame: firstFrame) {
                        games.kirikiriSession = nil
                        DebugKiriKiriQueue.openNextLater(games)
                    }
                    .ignoresSafeArea()
                }
            }
            #endif
            #endif
            #if os(iOS)
            .modifier(OnboardingSheets())
            #endif
            .overlay {
                if let appID = games.endingSession {
                    SessionEndingView(game: sources.library.first { $0.appID == appID })
                }
            }
            // The controller launcher stays alive under a game; it must hear none of its presses.
            .onChange(of: gameOnScreen, initial: true) { _, open in ControllerInput.gameOnScreen = open }
    }

    /// An in-process game's session is open (Ren'Py games are gated by the runtime itself).
    private var gameOnScreen: Bool {
        games.artemisSession != nil || games.siglusSession != nil || games.lucaSession != nil
            || games.catSystemSession != nil || games.kirikiriSession != nil
    }

    @ViewBuilder private var content: some View {
        #if os(tvOS)
        TVHomeView()
        #else
        if controllers.isActive && !sources.library.isEmpty {
            LauncherView()
        } else {
            ShowcaseShell()
                .modifier(DebugCanvas())
        }
        #endif
    }
}

/// Shown between a game ending and the app closing, while its saves go up.
struct SessionEndingView: View {
    let game: LibraryGame?

    var body: some View {
        ZStack {
            Color.black
            if let game {
                RemoteImage(url: game.hero, fallback: game.header) { Color.black }
                    .opacity(0.4)
            }
            VStack(spacing: 18) {
                if let logo = game?.logo {
                    RemoteImage(url: logo, contentMode: .fit) { EmptyView() }
                        .frame(maxWidth: 320, maxHeight: 140)
                }
                ProgressView().tint(.white)
                Text("Saving your progress…")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Shiori closes when it's done.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
            .padding(32)
        }
        .ignoresSafeArea()
    }
}

// SHIORI_AUTOMATION: a Release build for smoke tests keeps these
// (`Scripts/release-smoke.sh`); shipped builds have neither flag.
#if DEBUG || SHIORI_AUTOMATION
/// Simulator test hooks, driven by launch arguments (`simctl launch … -ShioriAutoDownload 451760`).
/// `-ShioriAutoDownload <appid>` starts or resumes that download once the library loads;
/// `-ShioriAutoVerify <appid>` verifies an installed game; `-ShioriAutoPlay <appid>` starts it.
@MainActor
enum DebugAutomation {
    private static var done: Set<String> = []

    static func run(sources: SourceLibrary, games: GameLibrary, patches: PatchInstaller) {
        let defaults = UserDefaults.standard
        if let appID = UInt32(exactly: defaults.integer(forKey: "ShioriAutoDownload")), appID != 0,
           !done.contains("download"), let app = sources.library.first(where: { $0.appID == appID })
        {
            done.insert("download")
            games.download(app)
        }
        #if DEBUG
        // `-ShioriFakeDownload "<appid>,<appid>…"`: pretend downloads (the first runs, the rest
        // queue) ticking as real ones do, for measuring the screens; nothing is fetched.
        // `-ShioriFakePatch <appid>` (with `-ShioriFakePatchID <listed patch id>` to show it on
        // the game page) does the same for a patch download, ticking per network chunk.
        if let list = defaults.string(forKey: "ShioriFakeDownload"), !done.contains("fake") {
            done.insert("fake")
            for appID in list.split(separator: ",").compactMap({ UInt32($0) }) {
                if let game = sources.library.first(where: { $0.appID == appID }) { games.startFakeDownload(appID: appID, name: game.name) }
            }
        }
        if let appID = UInt32(exactly: defaults.integer(forKey: "ShioriFakePatch")), appID != 0, !done.contains("fakePatch") {
            done.insert("fakePatch")
            patches.startFakeJob(appID: appID, patchID: defaults.string(forKey: "ShioriFakePatchID") ?? "fake")
        }
        #endif
        if let appID = defaults.string(forKey: "ShioriAutoPlay").flatMap(UInt32.init), appID != 0, !done.contains("play") {
            done.insert("play")
            // `-ShioriInput "<s>:<x>,<y>;<s>:esc;…"` replays taps and keys into the game.
            if let input = defaults.string(forKey: "ShioriInput") { setenv("SHIORI_INPUT", input, 1) }
            games.play(appID: appID)
        }
        // `-ShioriKiriKiriGame <folder in Documents>` opens a KiriKiri game folder (one holding
        // base/) directly: for running the engine on a Mac (Designed for iPad).
        // Not on Apple TV, which has no KiriKiri game view (the session would open nothing).
        #if !os(tvOS)
        // Several, comma-separated, play one after another (each left by the player, the game or
        // `-ShioriKrkrLeaveAfter <seconds>`): leaving one game and starting the next.
        if let names = defaults.string(forKey: "ShioriKiriKiriGame"), !done.contains("kirikiri") {
            done.insert("kirikiri")
            DebugKiriKiriQueue.names = names.split(separator: ",").map(String.init)
            DebugKiriKiriQueue.openNext(games)
        }
        #endif
        // `-ShioriImportPatch <file in tmp/> -ShioriPatchGame <appid>` imports a patch.
        if let name = defaults.string(forKey: "ShioriImportPatch"), !done.contains("import"),
           let appID = UInt32(exactly: defaults.integer(forKey: "ShioriPatchGame")), appID != 0,
           let gameName = sources.library.first(where: { $0.appID == appID })?.name
        {
            done.insert("import")
            // Documents first (where the Files app puts things), else tmp/.
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let source = [documents, FileManager.default.temporaryDirectory].map { $0.appendingPathComponent(name) }
                .first { FileManager.default.fileExists(atPath: $0.path) } ?? documents.appendingPathComponent(name)
            let folder = games.folder(appID: appID, name: gameName)
            // Off the main thread with progress, as the game page imports.
            Task.detached {
                var shown = -1.0
                do {
                    let count = try PatchStore.importItem(at: source, gameFolder: folder) { written, total, file in
                        let fraction = total > 0 ? Double(written) / Double(total) : 0
                        guard fraction - shown >= 0.05 || fraction >= 1 else { return }
                        shown = fraction
                        NSLog("Shiori: importing %@: %.0f%% (%@)", name, fraction * 100, file)
                    }
                    NSLog("Shiori: imported %d patch files from %@", count, name)
                } catch {
                    NSLog("Shiori: patch import failed: %@", String(describing: error))
                }
            }
        }
        if let appID = UInt32(exactly: defaults.integer(forKey: "ShioriAutoVerify")), appID != 0, !done.contains("verify") {
            done.insert("verify")
            games.verify(appID: appID)
        }
    }
}
#endif

#if !os(tvOS)
/// `-ShioriKiriKiriGame A,B,…` (test hook): KiriKiri game folders in Documents, played one after
/// another, as a player leaves one game and opens the next. Does nothing in shipped builds.
@MainActor
enum DebugKiriKiriQueue {
    static var names: [String] = []

    static func openNext(_ games: GameLibrary) {
        #if DEBUG || SHIORI_AUTOMATION
        guard !names.isEmpty else { return }
        let name = names.removeFirst()
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = documents.appendingPathComponent(name, isDirectory: true)
        // Library folders are named "<app ID>-<name>": the ID picks the game's CxDec scheme, as a
        // launch from the library would. The session keeps app ID 0, so nothing syncs.
        let appID = ShioriKrkrRuntime.folderAppID(folder)
        Task { @MainActor in
            if appID != 0 {
                let runtimeCache = URL.cachesDirectory.appendingPathComponent("KiriKiri/\(folder.lastPathComponent)", isDirectory: true)
                await GARbroDatabase.prepare(appID: appID, runtimeCache: runtimeCache)
            }
            games.kirikiriSession = .init(appID: 0, folder: folder)
        }
        #endif
    }

    /// After a game is left: the next one, once the cover has gone.
    static func openNextLater(_ games: GameLibrary) {
        #if DEBUG || SHIORI_AUTOMATION
        guard !names.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { openNext(games) }
        #endif
    }
}
#endif
