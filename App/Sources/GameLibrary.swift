// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import BackgroundTasks
import Observation
import OSLog
import UIKit

private let log = Logger(subsystem: "com.owencramer.vnhub", category: "games")

/// `game.json`, written into each game folder once its download completes.
struct GameRecord: Codable, Equatable {
    var appID: UInt32
    var name: String
    /// Detected engine, or nil if none was recognised.
    var engine: EngineMatch?
    var installedAt: Date
    var sizeBytes: UInt64
}

/// Installed and in-progress games on this device.
///
/// Documents/Games/<appid>-<slug>/ holds base/, patch/, saves/ and game.json.
@MainActor @Observable
final class GameLibrary {
    enum Status: Equatable {
        case notInstalled
        /// Waiting for the download ahead of it; one game downloads at a time.
        case queued
        case preparing
        case downloading(DownloadProgress)
        /// A download was started and not finished; Resume retries the transfer.
        case paused(DownloadProgress?)
        case updating(DownloadProgress)
        case verifying(VerifyProgress)
        case installed(GameRecord)
        case failed(String, canResume: Bool)
    }

    /// A status without its progress: what a game is doing, which changes only when it moves
    /// from one state to the next (not with every progress report).
    enum Stage: Equatable {
        case notInstalled, queued, preparing, downloading, paused, updating, verifying, installed, failed

        init(_ status: Status) {
            switch status {
            case .notInstalled: self = .notInstalled
            case .queued: self = .queued
            case .preparing: self = .preparing
            case .downloading: self = .downloading
            case .paused: self = .paused
            case .updating: self = .updating
            case .verifying: self = .verifying
            case .installed: self = .installed
            case .failed: self = .failed
            }
        }
    }

    /// Each game's status in its own observable cell, so a progress report re-evaluates only
    /// the views showing that game's progress. One dictionary of statuses made every view
    /// that read any game's status (the shell, Home's shelves, every capsule in the grids)
    /// re-evaluate with each report, which made scrolling during a download hitch. The
    /// dictionary itself changes only when a game gets its first status.
    private var cells: [UInt32: StatusCell] = [:]

    /// The cells as a table of statuses, for the bookkeeping below (nil is not installed).
    private var statuses: StatusTable { StatusTable(library: self) }

    @MainActor
    struct StatusTable {
        let library: GameLibrary

        subscript(appID: UInt32) -> Status? {
            get { library.cells[appID].flatMap { $0.status == .notInstalled ? nil : $0.status } }
            nonmutating set { library.setStatus(newValue ?? .notInstalled, for: appID) }
        }
    }

    private func setStatus(_ status: Status, for appID: UInt32) {
        if let cell = cells[appID] {
            cell.update(status)
        } else if status != .notInstalled {
            cells[appID] = StatusCell(status)
        }
    }

    /// Last verify result per app, for display.
    private(set) var verifyReports: [UInt32: VerifyReport] = [:]

    private let sources: SourceLibrary
    private var tasks: [UInt32: Task<Void, Never>] = [:]
    /// The game downloading now, and the ones waiting behind it.
    private(set) var activeDownload: UInt32?
    private(set) var queue: [UInt32] = []
    /// Keeps the active download running while Shiori is in the background.
    #if os(iOS)
    private var backgroundTask: BGContinuedProcessingTask?
    #else
    /// Apple TV has no continued-processing tasks: downloads pause in the background.
    private var backgroundTask: AnyObject?
    #endif
    private static let backgroundTaskPrefix = "com.owencramer.vnhub.download"
    /// Downloads paused because the app went to the background, to restart on return.
    private var resumeOnForeground: [UInt32: String] = [:]

    static var gamesDirectory: URL {
        URL.shioriDocuments.appendingPathComponent("Games", isDirectory: true)
    }

    /// Regenerable runtime files (compiled bytecode, Ren'Py caches), kept out of the game folder.
    static func runtimeCache(appID: UInt32) -> URL {
        URL.cachesDirectory.appendingPathComponent("RenPy/\(appID)", isDirectory: true)
    }

    private static var installsDirectory: URL {
        URL.shioriSupport.appendingPathComponent("Installs", isDirectory: true)
    }

    init(sources: SourceLibrary) {
        self.sources = sources
        try? FileManager.default.createDirectory(at: Self.gamesDirectory, withIntermediateDirectories: true)
        scan()
    }

    /// The game's status with its latest progress. Reading it follows every progress report
    /// for that game: views that show progress read it, others read `stage(for:)` or
    /// `record(for:)`.
    func status(for appID: UInt32) -> Status { cells[appID]?.status ?? .notInstalled }

    /// What the game is doing, without progress: changes only between states.
    func stage(for appID: UInt32) -> Stage { cells[appID]?.stage ?? .notInstalled }

    /// The installed game's record, without following progress.
    func record(for appID: UInt32) -> GameRecord? { cells[appID]?.record }

    /// Whether anything of the game is on this device (installed, or a download started).
    func isOnDevice(_ appID: UInt32) -> Bool { stage(for: appID) != .notInstalled }

    /// Games with something on this device.
    var onDeviceAppIDs: Set<UInt32> { Set(cells.compactMap { $0.value.stage == .notInstalled ? nil : $0.key }) }

    /// Installed games' records by app id.
    var installedRecords: [UInt32: GameRecord] { cells.compactMapValues(\.record) }

    var isDownloading: Bool { activeDownload != nil }

    /// Downloads that are running, queued, paused or failed, for the downloads list.
    var downloadItems: [UInt32] {
        cells.compactMap { appID, cell in
            switch cell.stage {
            case .queued, .preparing, .downloading, .paused, .failed: appID
            default: nil
            }
        }
        .sorted { a, b in
            let rank = { (id: UInt32) -> Int in id == self.activeDownload ? 0 : (self.queue.firstIndex(of: id).map { $0 + 1 } ?? 1000) }
            return rank(a) < rank(b)
        }
    }

    // MARK: - Folders

    static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .init(identifier: "en_US"))
        var slug = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                slug.unicodeScalars.append(scalar)
            } else if !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        let trimmed = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "game" : String(trimmed.prefix(60))
    }

    /// The game's folder, reusing an existing `<appid>-…` folder if the name has changed since.
    func folder(appID: UInt32, name: String) -> URL {
        let prefix = "\(appID)-"
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: Self.gamesDirectory.path))?
            .first { $0.hasPrefix(prefix) }
        return Self.gamesDirectory.appendingPathComponent(existing ?? prefix + Self.slug(name), isDirectory: true)
    }

    private func install(appID: UInt32, folder: URL) -> SourceInstall {
        SourceInstall(
            root: folder.appendingPathComponent("base", isDirectory: true),
            stateDirectory: Self.installsDirectory.appendingPathComponent(String(appID), isDirectory: true)
        )
    }

    /// Rebuilds statuses from disk: `game.json` means installed, leftover bookkeeping means paused.
    func scan() {
        let fm = FileManager.default
        var rescans: [(GameRecord, URL)] = []
        for name in (try? fm.contentsOfDirectory(atPath: Self.gamesDirectory.path)) ?? [] {
            let url = Self.gamesDirectory.appendingPathComponent(name).appendingPathComponent("game.json")
            guard let data = try? Data(contentsOf: url),
                  let record = try? Self.decoder.decode(GameRecord.self, from: data)
            else { continue }
            sources.adopt(record, folder: url.deletingLastPathComponent())
            #if os(iOS)
            // Game files stay out of backups, so a restored or transferred iPhone brings back the
            // folder (game.json, saves, patches) without them: download again, saves kept.
            if !Self.isScreenshotLibrary,
               Self.isEmptyFolder(url.deletingLastPathComponent().appendingPathComponent("base", isDirectory: true)) {
                try? fm.removeItem(at: Self.installsDirectory.appendingPathComponent(String(record.appID), isDirectory: true))
                statuses[record.appID] = .notInstalled
                if sources.source(record.appID)?.location.isLocal == false { missingFiles[record.appID] = record.name }
                continue
            }
            #endif
            // Older records can be missing the engine, the project path or a correct version.
            let stale = record.engine == nil
                || (record.engine?.folder == nil && ["rpgmaker", "kirikiri"].contains(record.engine?.engine ?? ""))
                || (record.engine?.engine == RenPyEngine.id && record.engine.map(RenPyEngine.incompatibility) != nil)
                // Unity from before the layout check (any `_data` name), with no version or backend.
                || (record.engine?.engine == "unity" && record.engine?.version == nil && record.engine?.details["backend"] == nil)
            if stale { rescans.append((record, url)) }
            statuses[record.appID] = .installed(record)
        }
        // Legacy installs may contain thousands of assets. Inspect them one at
        // a time off the main thread, without overwriting a newer installation.
        Task {
            for (old, url) in rescans {
                let base = url.deletingLastPathComponent().appending(path: "base")
                let match = await Task.detached(priority: .utility) { EngineDetection.detect(gameRoot: base) }.value
                guard let match, match != old.engine, case .installed(old) = statuses[old.appID] else { continue }
                var record = old
                record.engine = match
                try? Self.encoder.encode(record).write(to: url, options: .atomic)
                statuses[record.appID] = .installed(record)
            }
        }
        for name in (try? fm.contentsOfDirectory(atPath: Self.installsDirectory.path)) ?? [] {
            guard let appID = UInt32(name), statuses[appID] == nil else { continue }
            let pending = Self.installsDirectory.appending(path: name).appending(path: "transfer.json")
            guard sources.source(appID) != nil, fm.fileExists(atPath: pending.path) else { continue }
            statuses[appID] = .paused(nil)
        }
    }

    /// Games whose files are gone (a restored or new iPhone), by app ID, with their names: they
    /// show as not downloaded, and the app offers to download them all again.
    var missingFiles: [UInt32: String] = [:]

    /// Downloads every game whose files are missing, in turn; saves and patches stay.
    func downloadMissingFiles() {
        for (appID, name) in missingFiles.sorted(by: { $0.value < $1.value }) { startDownload(appID: appID, name: name) }
        missingFiles = [:]
    }

    /// The made-up screenshot library's games have records but no files.
    private static var isScreenshotLibrary: Bool {
        #if DEBUG
        ScreenshotLibrary.isOn
        #else
        false
        #endif
    }

    private static func isEmptyFolder(_ url: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).allSatisfy { $0.hasPrefix(".") }
    }

    // MARK: - Download

    /// Starts or resumes downloading the game into its folder.
    func download(_ game: LibraryGame) {
        guard stage(for: game.appID) == .notInstalled else { return }
        startDownload(appID: game.appID, name: game.name)
    }

    private func startDownload(appID: UInt32, name: String) {
        guard tasks[appID] == nil, let source = sources.source(appID), record(for: appID) == nil else { return }
        #if DEBUG
        if fakeDownloads.contains(appID) { return startFakeDownload(appID: appID, name: name) }
        #endif
        names[appID] = name
        if let active = activeDownload, active != appID {
            if !queue.contains(appID) { queue.append(appID) }
            statuses[appID] = .queued
            return
        }
        queue.removeAll { $0 == appID }
        activeDownload = appID
        beginBackgroundTask(appID: appID, name: name)
        let folder = folder(appID: appID, name: name)
        let install = install(appID: appID, folder: folder)
        statuses[appID] = .preparing
        latestProgress[appID] = nil
        progressGates[appID] = nil
        updateIdleTimer()

        tasks[appID] = Task {
            do {
                guard !source.location.isLocal else { throw CocoaError(.fileReadNoSuchFile) }
                try Self.prepareFolder(folder)
                let scan = try await install.copy(from: source.location) { progress in
                    Task { @MainActor in self.report(progress, for: appID) }
                }
                do {
                    let record = try await Self.finish(appID: appID, name: name, folder: folder, install: install, scan: scan)
                    statuses[appID] = .installed(record)
                    try? FileManager.default.removeItem(at: install.pending)
                } catch {
                    try? FileManager.default.removeItem(at: install.root)
                    try? FileManager.default.removeItem(at: folder.appending(path: "game.json"))
                    throw error
                }
                onInstalled(appID, folder)
            } catch is CancellationError {
                statuses[appID] = .paused(lastProgress(appID))
                log.notice("Paused \(appID)")
            } catch let error as URLError where error.code == .cancelled {
                statuses[appID] = .paused(lastProgress(appID))
                log.notice("Paused \(appID)")
            } catch {
                statuses[appID] = .failed(Self.message(for: error), canResume: true)
                log.error("Download \(appID) failed: \(String(describing: error), privacy: .public)")
            }
            tasks[appID] = nil
            activeDownload = nil
            if let name = pendingDeletes.removeValue(forKey: appID) { performDelete(appID: appID, name: name) }
            endBackgroundTask(success: { if case .installed = statuses[appID] { true } else { false } }())
            updateIdleTimer()
            startNextQueued()
        }
    }

    #if DEBUG
    /// Games downloading for show (`-ShioriFakeDownload`); Resume restarts the fake, never a real copy.
    @ObservationIgnored private var fakeDownloads: Set<UInt32> = []

    /// `-ShioriFakeDownload <appid>` (debug): progress for a download that isn't happening,
    /// reported like a real one (every 250 ms, ~24 MB/s of a 2 GB game), with
    /// nothing fetched or written, to measure what a progress tick costs the screens.
    func startFakeDownload(appID: UInt32, name: String) {
        guard tasks[appID] == nil else { return }
        fakeDownloads.insert(appID)
        names[appID] = name
        if let active = activeDownload, active != appID {
            if !queue.contains(appID) { queue.append(appID) }
            statuses[appID] = .queued
            return
        }
        queue.removeAll { $0 == appID }
        activeDownload = appID
        statuses[appID] = .preparing
        let total: UInt64 = 2_000_000_000
        var done = lastProgress(appID)?.completedBytes ?? 0
        tasks[appID] = Task {
            while !Task.isCancelled, done < total {
                try? await Task.sleep(for: .milliseconds(250))
                done = min(total, done + 6_000_000)
                report(DownloadProgress(phase: .downloading, totalBytes: total, completedBytes: done), for: appID)
            }
            statuses[appID] = done < total ? .paused(lastProgress(appID)) : nil
            tasks[appID] = nil
            activeDownload = nil
            startNextQueued()
        }
    }
    #endif

    private func startNextQueued() {
        guard activeDownload == nil, let next = queue.first, let name = names[next] else { return }
        queue.removeFirst()
        startDownload(appID: next, name: name)
    }

    private func report(_ progress: DownloadProgress, for appID: UInt32) {
        // Progress callbacks can trail a pause; don't let them overwrite it.
        guard tasks[appID] != nil else { return }
        let previous = latestProgress[appID]
        latestProgress[appID] = progress
        switch progress.phase {
        case .preparing: statuses[appID] = .preparing
        case .downloading, .finishing:
            let force = previous?.phase != progress.phase || progress.completedBytes >= progress.totalBytes
            guard progressGates[appID, default: ProgressGate()].admit(progress.fraction, force: force) else { return }
            let shown: DownloadProgress? = if case let .downloading(shown) = statuses[appID] { shown } else { nil }
            let before = shown.map { Int($0.fraction * 20) } ?? -1
            statuses[appID] = .downloading(progress)
            updateBackgroundTask(progress)
            if Int(progress.fraction * 20) != before {
                log.notice("Download \(appID): \(progress.completedBytes) of \(progress.totalBytes) bytes")
            }
        }
    }

    /// Every progress report as it came, and which were shown (`ProgressGate`); not observed.
    @ObservationIgnored private var latestProgress: [UInt32: DownloadProgress] = [:]
    @ObservationIgnored private var progressGates: [UInt32: ProgressGate] = [:]

    private func lastProgress(_ appID: UInt32) -> DownloadProgress? {
        if case .downloading = statuses[appID], let latest = latestProgress[appID] { return latest }
        if case let .downloading(progress) = statuses[appID] { return progress }
        if case let .paused(progress) = statuses[appID] { return progress }
        return nil
    }

    func pause(appID: UInt32) {
        if queue.contains(appID) {
            queue.removeAll { $0 == appID }
            statuses[appID] = .paused(nil)
            return
        }
        tasks[appID]?.cancel()
    }

    func resume(appID: UInt32, name: String) {
        startDownload(appID: appID, name: name)
    }

    private static func prepareFolder(_ folder: URL) throws {
        let fm = FileManager.default
        for sub in ["patch/game", "saves"] {
            try fm.createDirectory(at: folder.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
        }
    }

    /// Save the layout detected from the same Files selection that was copied.
    @concurrent private static func finish(
        appID: UInt32, name: String, folder: URL, install: SourceInstall, scan: EngineScanResult
    ) async throws -> GameRecord {
        var base = install.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try base.setResourceValues(values)
        let record = GameRecord(appID: appID, name: name, engine: scan.engine, installedAt: .now, sizeBytes: scan.installSize)
        try encoder.encode(record).write(to: folder.appendingPathComponent("game.json"), options: .atomic)
        return record
    }

    func syncAllSaveLocations(appID: UInt32) async {
        await syncSaves(appID: appID, direction: .both)
    }

    // MARK: - Saves (iCloud)

    enum SaveSyncState: Equatable {
        case idle
        case syncing
        case synced(Date, String)
        case unavailable
        case failed(String)
    }

    private(set) var saveSync: [UInt32: SaveSyncState] = [:]
    /// The game being played, whose saves are pushed when the app backgrounds or the game quits.
    private var playingAppID: UInt32?

    /// What Play is doing before the game appears.
    enum LaunchPhase: Equatable {
        case iCloud, starting

        var label: String {
            switch self {
            case .iCloud: "Syncing saves…"
            case .starting: "Starting…"
            }
        }
    }

    /// Told when a game's download finishes and it's installed (app id, game folder), so the
    /// patches chosen before the download install. Set by the app.
    @ObservationIgnored var onInstalled: (UInt32, URL) -> Void = { _, _ in }

    /// The game being launched and how far along, until the game takes over the screen.
    private(set) var launching: (appID: UInt32, phase: LaunchPhase)?

    func launchPhase(for appID: UInt32) -> LaunchPhase? {
        launching?.appID == appID ? launching?.phase : nil
    }

    func isCloudSaveEnabled(_ appID: UInt32) -> Bool {
        UserDefaults.standard.object(forKey: "iCloudSaves.\(appID)") as? Bool ?? true
    }

    func setCloudSave(_ appID: UInt32, enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "iCloudSaves.\(appID)")
        if enabled { Task { await syncSaves(appID: appID, direction: .both) } }
    }

    /// Syncs one game's saves with iCloud off the main thread and records the outcome.
    /// A sync already running for the game is waited for first, so two never overlap.
    func syncSaves(appID: UInt32, direction: SaveSync.Direction) async {
        guard isCloudSaveEnabled(appID), case let .installed(record) = statuses[appID] else { return }
        if let running = syncTasks[appID] { await running.value }
        let saves = folder(appID: appID, name: record.name).appendingPathComponent("saves", isDirectory: true)
        saveSync[appID] = .syncing
        let started = Date()
        let task = Task.detached(priority: .userInitiated) {
            (SavePushLedger.newestSave(in: saves), Self.syncNow(appID: appID, saves: saves, direction: direction))
        }
        syncTasks[appID] = Task { _ = await task.value }
        let (newest, outcome) = await task.value
        syncTasks[appID] = nil
        noteSyncOutcome(outcome, for: appID, pushed: direction == .pull ? nil : (started, newest))
    }

    private var syncTasks: [UInt32: Task<Void, Never>] = [:]

    /// Syncs every installed game's saves with iCloud at launch: first the catch-up (saves
    /// left behind last time go up), then both ways.
    func syncAllSaves() async {
        let installed = installedAppIDs
        for appID in installed { await catchUpICloud(appID: appID) }
        for appID in installed { await syncSaves(appID: appID, direction: .both) }
    }

    private var installedAppIDs: [UInt32] {
        cells.compactMap { appID, cell in cell.stage == .installed ? appID : nil }.sorted()
    }

    private func savesFolder(_ appID: UInt32) -> URL? {
        guard case let .installed(record) = statuses[appID] else { return nil }
        return folder(appID: appID, name: record.name).appendingPathComponent("saves", isDirectory: true)
    }

    // MARK: - Save catch-up

    // Saves can be left behind: the app force quit or crashed before pushing, or iOS ended
    // its background time first. Each push is recorded (`SavePushLedger`); a game whose save
    // files are newer than its last push gets pushed before anything is pulled over them:
    // at launch and before a game starts.
    // The usual rules hold: newest wins per file, and the older copy is kept.

    private nonisolated static func ledgerCheck(_ destination: SavePushLedger.Destination, appID: UInt32, saves: URL) async -> SavePushLedger.Check {
        await Task.detached(priority: .userInitiated) { SavePushLedger.check(destination, appID: appID, saves: saves) }.value
    }

    /// Pushes the game's saves to iCloud if any are newer than its last iCloud push.
    func catchUpICloud(appID: UInt32) async {
        guard isCloudSaveEnabled(appID), let saves = savesFolder(appID) else { return }
        switch await Self.ledgerCheck(.iCloud, appID: appID, saves: saves) {
        case .upToDate:
            return
        case let .pending(newest, lastPush):
            log.notice("Catch-up \(appID): saves from \(newest, privacy: .public) never reached iCloud (last push \(lastPush?.description ?? "none", privacy: .public)); pushing")
        case let .unknown(newest):
            log.notice("Catch-up \(appID): no iCloud push recorded (newest save \(newest, privacy: .public)); pushing")
        }
        await syncSaves(appID: appID, direction: .push)
    }

    #if DEBUG
    /// The screenshot library: saves shown as synced a few minutes ago, as on a device that
    /// has been syncing.
    func showScreenshotSync() {
        let when = Date.now.addingTimeInterval(-540)
        for appID in installedAppIDs {
            saveSync[appID] = .synced(when, "Up to date")
        }
    }
    #endif

    // MARK: - Saves on going to the background

    /// How long the background save may take in all; iOS allows about 30 seconds.
    private static let backgroundSaveDeadline: Duration = .seconds(20)
    /// How long to wait for the game's own autosave to land in `saves/`.
    private nonisolated static let autosaveWait: Duration = .seconds(4)

    /// The game being played right now, in any engine.
    var runningGameAppID: UInt32? {
        if let playingAppID { return playingAppID }
        return [artemisSession, kirikiriSession, siglusSession, lucaSession, catSystemSession]
            .compactMap { $0?.appID }.first { $0 != 0 }
    }

    private var backgroundSave: (id: UIBackgroundTaskIdentifier, steps: Task<Void, Never>, deadline: Task<Void, Never>)?

    /// Wait for the autosave, then push it to iCloud within the background time limit.
    func saveRunningGameForBackground() {
        guard backgroundSave == nil, let appID = runningGameAppID, case let .installed(record) = statuses[appID],
              let saves = savesFolder(appID) else { return }
        let engine = record.engine?.engine ?? "?"
        let entered = Date()
        log.notice("Background save \(appID) (\(engine, privacy: .public)): started")
        let id = UIApplication.shared.beginBackgroundTask(withName: "Save sync on background") { [weak self] in
            MainActor.assumeIsolated {
                log.error("Background save \(appID): iOS ended the background time; the rest is caught up next launch")
                if let self, let current = self.backgroundSave { self.endBackgroundSave(current.id, reason: "expired") }
            }
        }
        let steps = Task { [weak self] in
            await self?.backgroundSaveSteps(appID: appID, engine: engine, saves: saves, entered: entered)
            self?.endBackgroundSave(id, reason: "done")
        }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: Self.backgroundSaveDeadline)
            guard !Task.isCancelled else { return }
            log.error("Background save \(appID): deadline reached; the rest is caught up next launch")
            self?.endBackgroundSave(id, reason: "deadline")
        }
        backgroundSave = (id, steps, deadline)
    }

    private func endBackgroundSave(_ id: UIBackgroundTaskIdentifier, reason: String) {
        guard let current = backgroundSave, current.id == id else { return }
        backgroundSave = nil
        current.deadline.cancel()
        if reason != "done" { current.steps.cancel() }
        log.notice("Background save: background task ended (\(reason, privacy: .public))")
        UIApplication.shared.endBackgroundTask(id)
    }

    private func backgroundSaveSteps(appID: UInt32, engine: String, saves: URL, entered: Date) async {
        // 1. The game's own save. Ren'Py autosaves and writes its reload save as it leaves the
        // screen, Luca and CatSystem2 autosave, Siglus saves the place into one of the game's
        // slots (as the app resigns active, while the GPU and the engine are still its);
        // KiriKiri writes its system data then too, and Artemis its globals.
        let written = await Self.waitForSaveWrites(in: saves, since: entered.addingTimeInterval(-3))
        log.notice("Background save \(appID) step 1, game's save (\(engine, privacy: .public)): \(written.isEmpty ? "no new files" : "wrote " + written.joined(separator: ", "), privacy: .private)")
        guard !Task.isCancelled else { return }

        // 2. iCloud.
        if isCloudSaveEnabled(appID) {
            await syncSaves(appID: appID, direction: .push)
            log.notice("Background save \(appID) step 2, iCloud: \(String(describing: self.saveSync[appID] ?? .idle), privacy: .public)")
        } else {
            log.notice("Background save \(appID) step 2, iCloud: off for this game")
        }
    }

    /// Waits for the game's save files to stop changing (at least a second, at most
    /// `autosaveWait`), then returns the files written since `since`.
    private nonisolated static func waitForSaveWrites(in saves: URL, since: Date) async -> [String] {
        let clock = ContinuousClock()
        let start = clock.now
        var last = await Task.detached { SaveSync.files(in: saves) }.value
        var quietSince = clock.now
        while clock.now - start < autosaveWait, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            let now = await Task.detached { SaveSync.files(in: saves) }.value
            if now != last { last = now; quietSince = clock.now }
            if clock.now - start >= .seconds(1), clock.now - quietSince >= .milliseconds(750) { break }
        }
        return last.filter { $0.value >= since }.keys.sorted()
    }

    /// Set once a game has ended, while its saves go up before the app closes.
    private(set) var endingSession: UInt32?
    /// Why the last game couldn't start, shown as an alert.
    var launchFailure: String?

    /// The game returned. Put the hub back with a "saving" screen, sync without blocking the
    /// main thread (iOS kills an app whose main thread can't answer), then close.
    private func gameEnded(appID: UInt32, status: Int32) {
        launching = nil
        // The game never started: nothing to sync, and the app can carry on.
        if record(for: appID)?.engine?.engine == RenPyEngine.id,
           status == RenPyEngine.notStarted || status == RenPyEngine.runtimeNotLoaded {
            shiori_renpy_restore_hub()
            playingAppID = nil
            launchFailure = RenPyEngine.lastSessionError()
                ?? (status == RenPyEngine.runtimeNotLoaded ? "The game engine couldn't load." : "The game couldn't start.")
            log.error("Ren'Py didn't start (status \(status)): \(self.launchFailure ?? "", privacy: .public)")
            return
        }
        endingSession = appID
        #if os(iOS)
        // Shiori closes after an SDL game, so the session's report goes now.
        PlayerReports.shared.ended(appID: appID)
        #endif
        shiori_renpy_restore_hub()
        let background = UIApplication.shared.beginBackgroundTask(withName: "Save sync after game")
        Task {
            pushRunningGameSaves()
            log.notice("Session \(appID) closed after save sync (game status \(status))")
            UIApplication.shared.endBackgroundTask(background)
            exit(status == 0 ? 0 : 1)
        }
    }

    /// Synchronous iCloud push for the Ren'Py game that just quit, before Shiori exits.
    /// Runs `work`, returning when it finishes or after `seconds`, whichever comes first
    /// (the work carries on in the background if the time runs out).
    nonisolated static func firstOf(seconds: Double, _ work: @escaping @Sendable () async -> Void) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
        }
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task {
                await work()
                if once.claim() { continuation.resume() }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if once.claim() { continuation.resume() }
            }
        }
    }

    func pushRunningGameSaves() {
        guard let appID = playingAppID else { return }
        guard isCloudSaveEnabled(appID), case let .installed(record) = statuses[appID] else { return }
        let saves = folder(appID: appID, name: record.name).appendingPathComponent("saves", isDirectory: true)
        let started = Date()
        let newest = SavePushLedger.newestSave(in: saves)
        noteSyncOutcome(Self.syncNow(appID: appID, saves: saves, direction: .push), for: appID, pushed: (started, newest))
    }

    /// `pushed`: for a sync that sends files up, when it started and the newest save then,
    /// recorded on success for the next launch's catch-up.
    private func noteSyncOutcome(_ outcome: Result<SaveSync.Result, Error>, for appID: UInt32, pushed: (at: Date, newest: Date?)? = nil) {
        switch outcome {
        case let .success(result):
            saveSync[appID] = .synced(.now, result.summary)
            log.notice("Saves \(appID): \(result.summary, privacy: .public)")
            if let pushed { SavePushLedger.record(.iCloud, appID: appID, pushedAt: pushed.at, newestSave: pushed.newest) }
        case let .failure(error as SaveSync.Error) where error == .unavailable:
            saveSync[appID] = .unavailable
            log.notice("Saves \(appID): iCloud isn't available, nothing synced")
        case let .failure(error):
            saveSync[appID] = .failed(error.localizedDescription)
            log.error("Save sync \(appID) failed: \(String(describing: error), privacy: .public)")
        }
    }

    private nonisolated static func syncNow(appID: UInt32, saves: URL, direction: SaveSync.Direction) -> Result<SaveSync.Result, Error> {
        Result {
            try SaveSync.withRemoteRoot { root in
                guard let root else { throw SaveSync.Error.unavailable }
                let remote = root.appendingPathComponent(String(appID), isDirectory: true)
                // Before anything moves: the files the removed "pick up where you left off" left behind.
                let removed = ResumeLeftovers.removeOnce(appID: appID, local: saves, remote: remote)
                if !removed.isEmpty { NSLog("Saves %u: removed Shiori's old resume files %@", appID, removed.joined(separator: ", ")) }
                // Another device erased this game's saves: set this one's aside before they upload again.
                if let backup = try? SaveSync.applyErase(appID: appID, local: saves, root: root) {
                    NSLog("Saves %u: erased on another device, moved to %@", appID, backup.path)
                }
                return try SaveSync.sync(local: saves, remote: remote, direction: direction)
            }
        }
    }

    /// Erases a game's saves for a fresh start: this device's move to a backup, and the iCloud
    /// copy is deleted, with a marker so the other devices set theirs aside too.
    func eraseSaves(appID: UInt32) async throws {
        guard runningGameAppID != appID, let saves = savesFolder(appID) else { return }
        if let running = syncTasks[appID] { await running.value }
        let backup = try await Task.detached(priority: .userInitiated) {
            try SaveSync.withRemoteRoot { try SaveSync.erase(appID: appID, local: saves, root: $0) }
        }.value
        saveSync[appID] = nil
        log.notice("Saves \(appID): erased\(backup.map { ", backup in \($0.path)" } ?? "", privacy: .private)")
    }

    /// One step before a game starts, shown on the Play button, given `seconds` at most: iCloud
    /// can wait indefinitely on a new or just-restored iPhone, and GitHub on a poor
    /// network. Past that the game starts with what's here, and the step finishes behind it.
    private func launchStep(_ phase: LaunchPhase, appID: UInt32, seconds: Double, _ work: @escaping @Sendable () async -> Void) async {
        launching = (appID, phase)
        let started = Date()
        await Self.firstOf(seconds: seconds, work)
        if Date().timeIntervalSince(started) >= seconds - 0.1 {
            log.error("Launch \(appID): \(phase.label, privacy: .public) still going after \(Int(seconds)) s; starting without it")
        }
    }

    // MARK: - Play

    /// Why the game can't be played, or nil if Play should be offered.
    func playBlocker(appID: UInt32) -> String? {
        guard let record = record(for: appID) else { return "Not downloaded." }
        if let message = Playability.unsupportedMessage(record.engine, appID: appID) { return message }
        guard let engine = record.engine else { return "Shiori didn't recognise this game's engine." }
        #if os(tvOS)
        // Their game views aren't in the tvOS app: a session would open nothing.
        if Playability.iOSOnlyEngines.contains(engine.engine) { return Playability.notOnAppleTVMessage(engine.engine) }
        #endif
        if Playability.windowEngines.contains(engine.engine) || engine.engine == RPGMaker.id { return nil }
        guard engine.engine == RenPyEngine.id else {
            return "\(EngineDetection.displayName(for: engine.engine)) isn't supported."
        }
        return RenPyEngine.incompatibility(engine)
    }

    /// A game played in-process (Artemis, KiriKiri); leaving returns here.
    struct ArtemisSession: Identifiable {
        let appID: UInt32
        let folder: URL
        /// Shown until the game draws its first frame, like Ren'Py's launch cover.
        var cover = LaunchCover.Art()
        var id: UInt32 { appID }
    }

    var artemisSession: ArtemisSession? {
        didSet {
            // Leaving an Artemis game: send its saves up.
            if let ended = oldValue, artemisSession == nil {
                Task { await syncSaves(appID: ended.appID, direction: .push) }
            }
        }
    }

    /// A KiriKiri game being played (ShioriKrkr runs in-process; leaving returns here).
    var kirikiriSession: ArtemisSession? {
        didSet {
            // Leaving: send its saves up.
            if let ended = oldValue, kirikiriSession == nil, ended.appID != 0 {
                Task {
                    await syncSaves(appID: ended.appID, direction: .push)
                }
            }
        }
    }

    /// A Siglus game being played (siglus_rs runs in-process; leaving returns here).
    var siglusSession: ArtemisSession? {
        didSet {
            // Leaving: send its saves up.
            if let ended = oldValue, siglusSession == nil, ended.appID != 0 {
                Task {
                    await syncSaves(appID: ended.appID, direction: .push)
                }
            }
        }
    }

    /// A Luca System game being played (LucaKit, in-process; leaving returns here).
    var lucaSession: ArtemisSession? {
        didSet {
            // Leaving: send its saves up (Shiori's own format, so iCloud only).
            if let ended = oldValue, lucaSession == nil, ended.appID != 0 {
                Task { await syncSaves(appID: ended.appID, direction: .push) }
            }
        }
    }

    /// A CatSystem2 game being played (CatSystemKit, in-process; leaving returns here).
    var catSystemSession: ArtemisSession? {
        didSet {
            // Leaving: send its saves up (Shiori's own format, so iCloud only).
            if let ended = oldValue, catSystemSession == nil, ended.appID != 0 {
                Task { await syncSaves(appID: ended.appID, direction: .push) }
            }
        }
    }

    #if os(visionOS)
    // SDL must create its window in the new scene, never the library's scene.
    @ObservationIgnored private var pendingLaunch: (@MainActor () -> Void)?

    func attachGameScene(_ scene: UIWindowScene) {
        guard let pendingLaunch else { return }
        self.pendingLaunch = nil
        launching = nil
        shiori_vision_bind_scene(scene)
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { pendingLaunch() } }
    }

    func closeGameWindow(appID: UInt32) {
        guard runningGameAppID == appID, endingSession == nil else { return }
        if pendingLaunch != nil {
            pendingLaunch = nil
            playingAppID = nil
            launching = nil
        } else if playingAppID != nil {
            // The SDL engines can't restart in-process. Ask them to flush saves,
            // even when the user closed the scene without its confirmation sheet.
            if record(for: appID)?.engine?.engine == RPGMaker.id { MKXPRuntime.stop() }
            else { shiori_vision_control(5) }
            Task {
                try? await Task.sleep(for: .seconds(3))
                guard playingAppID == appID, endingSession == nil else { return }
                pushRunningGameSaves()
                exit(0)
            }
        } else {
            LaptopPad.shared.game?.leave()
            // The user may close the window while the launch cover is still up.
            artemisSession = nil
            kirikiriSession = nil
            siglusSession = nil
            lucaSession = nil
            catSystemSession = nil
        }
    }
    #endif

    /// Hands the app over to the game. Ren'Py exits the app when the game quits.
    func play(appID: UInt32) {
        guard runningGameAppID == nil, playBlocker(appID: appID) == nil, tasks[appID] == nil, launching == nil,
              case let .installed(record) = statuses[appID], let engine = record.engine
        else { return }
        let entry = sources.source(appID)?.game
        let title = entry?.name ?? record.name
        #if os(iOS)
        // The first game on an engine: its controls first, before the engine takes the screen.
        if ControlsGuide.shared.interceptPlay(appID: appID, engine: engine.engine, gameName: title) { return }
        #endif
        let install = folder(appID: appID, name: record.name)
        let folder: URL
        do { folder = try engine.launchFolder(in: install) }
        catch { launchFailure = error.localizedDescription; return }
        if Playability.windowEngines.contains(engine.engine) {
            launching = (appID, .iCloud)
            let coverFolder = Self.runtimeCache(appID: appID).appendingPathComponent("cover", isDirectory: true)
            Task {
                // The cover's art downloads while saves sync (usually from URLCache).
                async let cover = Self.fetchCover(hero: entry?.hero ?? entry?.header, logo: entry?.logo, into: coverFolder)
                // Saves left behind here go up before anything is pulled over them.
                await launchStep(.iCloud, appID: appID, seconds: 15) { await self.catchUpICloud(appID: appID) }
                await launchStep(.iCloud, appID: appID, seconds: 20) { await self.syncSaves(appID: appID, direction: .pull) }
                #if !os(tvOS)
                if engine.engine == "kirikiri" {
                    let runtimeCache = URL.cachesDirectory.appendingPathComponent("KiriKiri/\(folder.lastPathComponent)", isDirectory: true)
                    await launchStep(.starting, appID: appID, seconds: 20) {
                        await GARbroDatabase.prepare(appID: appID, runtimeCache: runtimeCache)
                    }
                }
                #endif
                let (heroFile, logoFile) = await cover
                let art = LaunchCover.Art(hero: heroFile.flatMap { UIImage(contentsOfFile: $0.path) },
                                          logo: logoFile.flatMap { UIImage(contentsOfFile: $0.path) },
                                          title: title)
                launching = nil
                if engine.engine == "kirikiri" {
                    kirikiriSession = ArtemisSession(appID: appID, folder: folder, cover: art)
                } else if engine.engine == "siglus" {
                    siglusSession = ArtemisSession(appID: appID, folder: folder, cover: art)
                } else if engine.engine == "luca" {
                    lucaSession = ArtemisSession(appID: appID, folder: folder, cover: art)
                } else if engine.engine == "catsystem2" {
                    catSystemSession = ArtemisSession(appID: appID, folder: folder, cover: art)
                } else {
                    artemisSession = ArtemisSession(appID: appID, folder: folder, cover: art)
                }
                // Home's "last played" (synced) changes once the launch cover has slid over the
                // library, so Continue Playing doesn't reshuffle under the finger.
                try? await Task.sleep(for: .milliseconds(600))
                PlayHistory.shared.recordLaunch(appID)
            }
            return
        }
        let saves = install.appendingPathComponent("saves", isDirectory: true)
        try? FileManager.default.createDirectory(at: saves, withIntermediateDirectories: true)
        #if os(visionOS)
        launching = (appID, .iCloud)
        #else
        playingAppID = appID
        #endif
        let coverFolder = Self.runtimeCache(appID: appID).appendingPathComponent("cover", isDirectory: true)
        Task {
            // The launch cover's art downloads while saves sync (usually from URLCache).
            async let cover = Self.fetchCover(hero: entry?.hero ?? entry?.header, logo: entry?.logo, into: coverFolder)
            // Saves left behind here go up first, so the pulls never overwrite them.
            await launchStep(.iCloud, appID: appID, seconds: 15) { await self.catchUpICloud(appID: appID) }
            await launchStep(.iCloud, appID: appID, seconds: 20) { await self.syncSaves(appID: appID, direction: .pull) }
            launching = (appID, .starting)
            PlayHistory.shared.recordLaunch(appID) // Home's "last played" (synced), as the game takes over.
            let (heroFile, logoFile) = await cover
            for (name, file) in [("SHIORI_COVER_HERO", heroFile), ("SHIORI_COVER_LOGO", logoFile)] {
                if let file { setenv(name, file.path, 1) } else { unsetenv(name) }
            }
            setenv("SHIORI_COVER_TITLE", title, 1)
            log.notice("Launching \(appID) with \(engine.engine) \(engine.version ?? "?", privacy: .public)")
            // Start from a run-loop block, not the main dispatch queue: the game runs inside
            // this call for as long as it plays, and SDL's nested run loop can only drain the
            // main queue (main-actor tasks, timers) if we aren't already occupying it.
            let launch: @MainActor () -> Void = {
                #if os(iOS)
                PlayerReports.shared.started(appID: appID, name: record.name, engine: engine.engine, engineVersion: engine.version)
                #endif
                #if !os(tvOS)
                if engine.engine == RPGMaker.id {
                    do {
                        let status = try MKXPRuntime.run(folder: folder, match: engine, saves: saves)
                        self.gameEnded(appID: appID, status: status)
                    } catch {
                        self.playingAppID = nil
                        self.launching = nil
                        self.launchFailure = error.localizedDescription
                    }
                    return
                }
                #endif
                let status = RenPyEngine.launch(appID: appID, gameFolder: folder, match: engine, saves: saves,
                                                cache: Self.runtimeCache(appID: appID))
                self.gameEnded(appID: appID, status: status)
            }
            #if os(visionOS)
            pendingLaunch = launch
            playingAppID = appID
            #else
            RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { launch() } }
            #endif
        }
    }

    /// Saves the cover's banner and logo to files the runtime can load. Gives up quickly:
    /// the cover falls back to the game's name.
    /// The image cropped to its non-transparent pixels, or nil if there's nothing to crop.
    nonisolated static func trimmingTransparentMargins(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var alpha = [UInt8](repeating: 0, count: width * height)
        let drawn = alpha.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0 ..< height {
            for x in 0 ..< width where alpha[y * width + x] > 8 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let margin = 4
        let crop = CGRect(x: max(0, minX - margin), y: max(0, minY - margin),
                          width: min(width, maxX + margin + 1) - max(0, minX - margin),
                          height: min(height, maxY + margin + 1) - max(0, minY - margin))
        guard crop.width < CGFloat(width) || crop.height < CGFloat(height),
              let cropped = cg.cropping(to: crop) else { return nil }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }

    nonisolated private static func fetchCover(hero: URL?, logo: URL?, into folder: URL) async -> (URL?, URL?) {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func fetch(_ url: URL?, as name: String) async -> URL? {
            guard let url else { return nil }
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 4)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse).map({ (200 ..< 300).contains($0.statusCode) }) ?? true,
                  let image = UIImage(data: data)
            else { return nil }
            // Logos sit on a wide transparent canvas; keep only the mark.
            let saved = name == "logo" ? (trimmingTransparentMargins(image)?.pngData() ?? data) : data
            let file = folder.appendingPathComponent(name)
            return (try? saved.write(to: file)) != nil ? file : nil
        }
        async let heroFile = fetch(hero, as: "hero")
        async let logoFile = fetch(logo, as: "logo")
        return await (heroFile, logoFile)
    }

    // MARK: - Update

    enum UpdateResult {
        case completed(Int)
        case failed(String)
    }

    private(set) var updateResults: [UInt32: UpdateResult] = [:]

    func update(appID: UInt32, scans: EngineScanStore) {
        guard tasks[appID] == nil, runningGameAppID != appID, launching?.appID != appID,
              case let .installed(record) = statuses[appID],
              let source = sources.source(appID), !source.location.isLocal else { return }
        let folder = folder(appID: appID, name: record.name)
        let install = install(appID: appID, folder: folder)
        statuses[appID] = .updating(DownloadProgress(phase: .preparing, totalBytes: 0, completedBytes: 0))
        updateResults[appID] = nil
        tasks[appID] = Task {
            var installed = record
            do {
                let (scan, count) = try await install.update(from: source.location) { progress in
                    Task { @MainActor in
                        if case .updating = self.statuses[appID] { self.statuses[appID] = .updating(progress) }
                    }
                }
                verifyReports[appID] = nil
                installed.sizeBytes = scan.installSize
                installed.engine = scan.engine
                if count > 0, scan.engine?.engine == RenPyEngine.id {
                    // The runner prefers generated caches over those in the updated game.
                    let cache = Self.runtimeCache(appID: appID)
                    for path in ["game/cache", "pycache"] { try? FileManager.default.removeItem(at: cache.appending(path: path)) }
                }
                try Self.encoder.encode(installed).write(to: folder.appending(path: "game.json"), options: .atomic)
                if var current = sources.source(appID), current.location == source.location {
                    scans.record(scan, for: appID)
                    if current.game.estimatedSize != scan.installSize {
                        current.game.estimatedSize = scan.installSize
                        try sources.update(current)
                    }
                }
                updateResults[appID] = .completed(count)
            } catch is CancellationError {
                updateResults[appID] = nil
            } catch {
                updateResults[appID] = .failed(error.localizedDescription)
            }
            statuses[appID] = .installed(installed)
            tasks[appID] = nil
            if let name = pendingDeletes.removeValue(forKey: appID) { performDelete(appID: appID, name: name) }
        }
    }

    // MARK: - Verify

    func verify(appID: UInt32) {
        guard tasks[appID] == nil, case let .installed(record) = statuses[appID] else { return }
        let install = install(appID: appID, folder: folder(appID: appID, name: record.name))
        statuses[appID] = .verifying(VerifyProgress(totalBytes: record.sizeBytes, checkedBytes: 0))
        tasks[appID] = Task {
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try install.verify { progress in
                        Task { @MainActor in
                            if case .verifying = self.statuses[appID] { self.statuses[appID] = .verifying(progress) }
                        }
                    }
                }.value
                verifyReports[appID] = report
                log.notice("Verified \(appID): \(report.checkedFiles) files, \(report.problems.count) differ, \(report.extraFiles.count) extra")
                for (path, problem) in report.problems.prefix(10) {
                    log.notice("Verify \(appID): \(path, privacy: .private) \(String(describing: problem), privacy: .public)")
                }
                for (path, problem) in report.problems.prefix(20) {
                    log.notice("  \(path, privacy: .private): \(String(describing: problem), privacy: .public)")
                }
            } catch {
                verifyReports[appID] = nil
                log.error("Verify \(appID) failed: \(String(describing: error), privacy: .public)")
            }
            statuses[appID] = .installed(record)
            tasks[appID] = nil
            if let name = pendingDeletes.removeValue(forKey: appID) { performDelete(appID: appID, name: name) }
        }
    }

    // MARK: - Delete

    /// Deletes the game's folder and bookkeeping. A running download or verify is stopped
    /// first, so nothing writes into the folder while it's being removed.
    func delete(appID: UInt32, name: String) {
        queue.removeAll { $0 == appID }
        if let task = tasks[appID] {
            pendingDeletes[appID] = name
            task.cancel()
            return
        }
        performDelete(appID: appID, name: name)
    }

    private var pendingDeletes: [UInt32: String] = [:]

    private func performDelete(appID: UInt32, name: String) {
        let folder = folder(appID: appID, name: name)
        try? FileManager.default.removeItem(at: install(appID: appID, folder: folder).stateDirectory)
        try? FileManager.default.removeItem(at: Self.runtimeCache(appID: appID))
        try? FileManager.default.removeItem(at: folder)
        if sources.source(appID)?.location.isLocal == true {
            do { try sources.remove(appID) } catch { sources.libraryError = error.localizedDescription }
        }
        statuses[appID] = nil
        verifyReports[appID] = nil
        updateResults[appID] = nil
        updateIdleTimer()
    }

    // MARK: - Background continuation

    #if os(iOS)
    /// Identifiers iOS accepted a launch handler for; submitting without one throws an
    /// exception, and registering one twice kills the app.
    private var registeredTaskIdentifiers: Set<String> = []
    private var refusedTaskIdentifiers: Set<String> = []

    /// Continued-processing handlers are registered on demand, one per concrete identifier
    /// matching the `.*` entry in Info.plist.
    private func registerBackgroundTask(_ identifier: String) -> Bool {
        if registeredTaskIdentifiers.contains(identifier) { return true }
        if refusedTaskIdentifiers.contains(identifier) { return false }
        let accepted = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated { self.adopt(task) }
        }
        if accepted { registeredTaskIdentifiers.insert(identifier) } else { refusedTaskIdentifiers.insert(identifier) }
        log.notice("Background download handler for \(identifier, privacy: .public): \(accepted)")
        return accepted
    }

    /// Asks iOS to keep the download running if the user leaves the app. iOS shows its own
    /// progress UI for it and may decline or end it; then the download pauses as before.
    private func beginBackgroundTask(appID: UInt32, name: String) {
        let identifier = "\(Self.backgroundTaskPrefix).\(appID)"
        guard UIApplication.shared.applicationState == .active, registerBackgroundTask(identifier) else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Downloading \(name)", subtitle: "Starting…")
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log.notice("Background continuation unavailable: \(String(describing: error), privacy: .public)")
        }
    }

    private func adopt(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask else { return }
        guard let appID = activeDownload, task.identifier.hasSuffix(".\(appID)") else {
            task.setTaskCompleted(success: false)
            return
        }
        task.progress.totalUnitCount = 1000
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // iOS needs the time back: pause, and pick up again when the app returns.
                if let name = self.name(of: appID) { self.resumeOnForeground[appID] = name }
                self.backgroundTask = nil
                self.tasks[appID]?.cancel()
                task.setTaskCompleted(success: false)
            }
        }
        backgroundTask = task
        log.notice("Background continuation granted for \(appID)")
    }

    private func updateBackgroundTask(_ progress: DownloadProgress) {
        guard let task = backgroundTask else { return }
        task.progress.completedUnitCount = Int64(progress.fraction * 1000)
        let done = progress.completedBytes.formatted(.byteCount(style: .file))
        let total = progress.totalBytes.formatted(.byteCount(style: .file))
        task.updateTitle(task.title, subtitle: "\(done) of \(total)")
    }

    private func endBackgroundTask(success: Bool) {
        guard let task = backgroundTask else { return }
        backgroundTask = nil
        task.setTaskCompleted(success: success)
    }
    #else
    private func beginBackgroundTask(appID: UInt32, name: String) {}
    private func updateBackgroundTask(_ progress: DownloadProgress) {}
    private func endBackgroundTask(success: Bool) {}
    #endif

    // MARK: - App lifecycle

    /// Pause when suspended and pick up again on return.
    func didEnterBackground() {
        // With a continued-processing task the download keeps going; otherwise pause it.
        guard backgroundTask == nil, let appID = activeDownload, let task = tasks[appID] else { return }
        if let name = name(of: appID) { resumeOnForeground[appID] = name }
        task.cancel()
    }

    func willEnterForeground() {
        let pending = resumeOnForeground
        resumeOnForeground = [:]
        for (appID, name) in pending { startDownload(appID: appID, name: name) }
    }

    /// Names of games downloaded this launch, for restarting them.
    private var names: [UInt32: String] = [:]

    private func name(of appID: UInt32) -> String? { names[appID] }

    /// Keeps the phone awake while a download runs, since locking it would pause the download.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isDownloading
    }

    private static func message(for error: Error) -> String {
        error.localizedDescription
    }

    private nonisolated static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// One game's status (`GameLibrary`). Observation is per property: `status` changes with
/// each published progress report, `stage` and `record` only when the game changes state,
/// so lists, shelves and filters that read those don't follow the progress.
@MainActor @Observable
final class StatusCell {
    private(set) var status: GameLibrary.Status
    private(set) var stage: GameLibrary.Stage
    private(set) var record: GameRecord?

    init(_ status: GameLibrary.Status) {
        self.status = status
        stage = .init(status)
        record = Self.record(of: status)
    }

    func update(_ status: GameLibrary.Status) {
        // Assigning an equal value would still notify observers.
        if status != self.status { self.status = status }
        let stage = GameLibrary.Stage(status)
        if stage != self.stage { self.stage = stage }
        // An update keeps the installation and its Files section in place.
        if case .updating = status { return }
        let record = Self.record(of: status)
        if record != self.record { self.record = record }
    }

    private static func record(of status: GameLibrary.Status) -> GameRecord? {
        if case let .installed(record) = status { record } else { nil }
    }
}

/// Decides which progress reports are worth showing: at most ten a second, and only when
/// what's on screen would change (a 0.1% step: the bar, the bytes done), so the views
/// following progress don't re-evaluate for nothing.
struct ProgressGate {
    private var lastTime: ContinuousClock.Instant?
    private var lastStep = -1

    static let interval: Duration = .milliseconds(100)

    /// Whether to publish `fraction` now; `force` for a change of phase or the end.
    mutating func admit(_ fraction: Double, force: Bool = false, now: ContinuousClock.Instant = .now) -> Bool {
        let step = Int((fraction * 1000).rounded(.down))
        if !force {
            guard step != lastStep else { return false }
            if let lastTime, now - lastTime < Self.interval { return false }
        }
        lastTime = now
        lastStep = step
        return true
    }
}
