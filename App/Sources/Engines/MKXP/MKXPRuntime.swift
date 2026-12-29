// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if !os(tvOS)
import AVFAudio
import GameController
import SwiftUI

/// The mobile engine owns a UIKit window and pumps the main run loop until
/// Ruby exits. GameLibrary then syncs the saves and closes the process.
@MainActor
enum MKXPRuntime {
    private static var api: ShioriMKXP?
    private static weak var window: UIWindow?
    private static var pad = GamePadReader()

    static func run(folder: URL, match: EngineMatch, saves: URL) throws -> Int32 {
        let fm = FileManager.default
        let root = URL.cachesDirectory.appending(path: "MKXP").appending(component: folder.lastPathComponent)
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try LayeredGameRoot.overlay(base: folder.appending(path: "base"), patch: folder.appending(path: "patch"), into: root)
        let log = folder.appending(path: "logs/mkxp-z.log")
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let index = RPGMaker.versions.firstIndex(where: { $0.name == match.version }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let version = RPGMaker.versions[index]
        let executable = match.details["archive"].map { ($0 as NSString).deletingPathExtension } ?? "Game"
        let names = try fm.contentsOfDirectory(atPath: root.path)
        if !names.contains(where: { $0.lowercased() == executable.lowercased() + ".ini" }) {
            // Resource-only releases omit the Windows launcher and its ini.
            let ini = "[Game]\nTitle=RPG Maker \(version.name)\nScripts=Data/Scripts.\(version.scripts)\n"
            try ini.write(to: root.appending(component: executable + ".ini"), atomically: true, encoding: .utf8)
        }
        // Some RGSS titles write Save01.rvdata2 (or a custom save directory)
        // relative to cwd. Run in the game's saves/ with temporary resource links.
        // Shiori syncs only regular files. Leave existing saves in place.
        let userData = saves.appending(path: "UserData")
        try fm.createDirectory(at: userData, withIntermediateDirectories: true)
        func removeLinks() {
            for url in (try? fm.contentsOfDirectory(at: saves, includingPropertiesForKeys: nil)) ?? [] {
                if let target = try? fm.destinationOfSymbolicLink(atPath: url.path),
                   target.hasSuffix("/Library/Caches/MKXP/\(root.lastPathComponent)/\(url.lastPathComponent)") {
                    try? fm.removeItem(at: url)
                }
            }
        }
        removeLinks()
        defer { removeLinks() }
        let existing = try fm.contentsOfDirectory(atPath: saves.path).map { $0.lowercased() }
        let writable = ["save", "saves", "save data", "savedata", "save_data"]
        for name in names where writable.contains(name.lowercased()) {
            try fm.createDirectory(at: saves.appending(component: name), withIntermediateDirectories: true)
        }
        // Don't open a bundled save slot through a link back into base/.
        let slots = names.map { $0.lowercased() }.filter { $0.hasPrefix("save") && $0.hasSuffix("." + version.scripts) }
        try LayeredGameRoot.overlay(base: root, patch: nil, into: saves, skipping: Set(existing + writable + slots))
        let options: [String: Any] = ["execName": executable, "rgssVersion": index + 1, "gameFolder": "",
                                      "allowSymlinks": true, "JITEnable": false, "YJITEnable": false]
        let overlay = try JSONSerialization.data(withJSONObject: options)
        guard let path = Bundle.main.privateFrameworksPath,
              let loaded = shiori_mkxp_load(path + "/ShioriMKXP.framework/ShioriMKXP") else {
            throw CocoaError(.executableLoad)
        }
        let engine = loaded.pointee
        api = engine
        let cwd = fm.currentDirectoryPath
        defer {
            fm.changeCurrentDirectoryPath(cwd)
            ControllerInput.gameReceiver = nil
            api = nil
        }
        engine.setLauncherIdentity("Shiori", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
        engine.setDebugLogPath(log.path)
        engine.setUserDataDirectory(userData.path)
        engine.setNetworkEnabled(false)
        engine.setCheatsEnabled(false)
        engine.setActiveRubyVersion(index == 2 ? MKXP_RUBY_19 : MKXP_RUBY_18)
        engine.setConfigOverlayJSON(String(decoding: overlay, as: UTF8.self))
        engine.setGameControllerCaptureEnabled(false)
        configureCallbacks(engine)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        engine.setGamePath(saves.path)
        ControllerInput.gameReceiver = { controller in
            for (button, down) in pad.read(controller) {
                let key: Int32 = switch button {
                case .left: 80
                case .right: 79
                case .up: 82
                case .down: 81
                case .a: 40
                case .b, .menu: 41
                case .x: 225
                case .y: 4
                case .lb: 20
                case .rb: 26
                case .options: 0
                }
                if key != 0 { send(key, down: down) }
                else if down { askToLeave() }
            }
        }
        let arg = strdup(Bundle.main.executablePath ?? "Shiori")
        defer { free(arg) }
        var argv = [arg, nil]
        return engine.run_app(1, &argv)
    }

    // The engine calls back from the Ruby thread, including during startup.
    nonisolated private static func configureCallbacks(_ engine: ShioriMKXP) {
        engine.setInfoMessageCallback({ message, _ in MKXPRuntime.notify(message, error: false) }, nil)
        engine.setErrorMessageCallback({ message, _ in MKXPRuntime.notify(message, error: true) }, nil)
        engine.setGameRectChangedCallback({ _, _, width, height, _ in
            DispatchQueue.main.async {
                MKXPRuntime.attachWindow()
                #if os(visionOS)
                VisionGameScene.shared.update(CGSize(width: CGFloat(width), height: CGFloat(height)))
                #endif
            }
        }, nil)
    }

    static func send(_ key: Int32, down: Bool) { api?.injectKeyEvent(key, down ? 1 : 0) }
    static func stop() { api?.requestTerminate() }

    private static func attachWindow() {
        guard let raw = api?.getGameWindow() else { return }
        let game = Unmanaged<UIWindow>.fromOpaque(raw).takeUnretainedValue()
        guard window !== game else { return }
        window = game
        #if os(visionOS)
        if let scene = VisionGameScene.shared.scene, game.windowScene !== scene { game.windowScene = scene }
        let interaction = GCEventInteraction()
        interaction.handledEventTypes = .gamepad
        game.addInteraction(interaction)
        game.makeKeyAndVisible()
        #else
        OrientationLock.set(.landscape, in: game.windowScene)
        guard let parent = game.rootViewController else { return }
        let host = UIHostingController(rootView: MKXPControls())
        parent.addChild(host)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        parent.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: parent.view.safeAreaLayoutGuide.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: parent.view.safeAreaLayoutGuide.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: parent.view.safeAreaLayoutGuide.bottomAnchor),
            host.view.heightAnchor.constraint(equalToConstant: 144)
        ])
        host.didMove(toParent: parent)
        #endif
    }

    nonisolated private static func notify(_ message: UnsafePointer<CChar>?, error: Bool) {
        let text = message.map(String.init(cString:)) ?? "The game stopped."
        DispatchQueue.main.async {
            attachWindow()
            let dismiss = {
                if error { api?.signalErrorDismissed() } else { api?.signalInfoDismissed() }
            }
            let presenter = window ?? UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
            guard let parent = presenter?.rootViewController, parent.presentedViewController == nil else {
                dismiss()
                return
            }
            let alert = UIAlertController(title: error ? "mkxp-z Error" : "mkxp-z", message: text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in dismiss() })
            parent.present(alert, animated: true)
        }
    }

    static func askToLeave() {
        guard let parent = window?.rootViewController, parent.presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Leave the game?", message: "Unsaved progress will be lost. Reopen Shiori to play again.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Keep Playing", style: .cancel))
        alert.addAction(UIAlertAction(title: "Leave", style: .destructive) { _ in stop() })
        parent.present(alert, animated: true)
    }
}

/// Holdable directions and action buttons. Key numbers are SDL scancodes.
struct MKXPControls: View {
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                key("chevron.left", 80)
                VStack(spacing: 2) {
                    key("chevron.up", 82)
                    key("chevron.down", 81)
                }
                key("chevron.right", 79)
            }
            #if !os(visionOS)
            Spacer()
            #endif
            VStack {
                Button("Leave", systemImage: "rectangle.portrait.and.arrow.right") { MKXPRuntime.askToLeave() }
                    .buttonStyle(.bordered)
                HStack { key("x.circle", 225); key("b.circle", 41); key("a.circle.fill", 40) }
            }
        }
        .padding(8)
    }

    private func key(_ symbol: String, _ code: Int32) -> some View {
        MKXPKey(symbol: symbol, code: code)
    }
}

private struct MKXPKey: View {
    let symbol: String
    let code: Int32
    @GestureState private var pressed = false
    @State private var release: Task<Void, Never>?

    var body: some View {
        Image(systemName: symbol)
            .font(.title2.bold())
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .background(pressed ? Color.accentColor : .black.opacity(0.48), in: Circle())
            .contentShape(Circle())
            .hoverEffect(.highlight)
            .gesture(DragGesture(minimumDistance: 0).updating($pressed) { _, state, _ in state = true })
            .onChange(of: pressed) { _, down in
                release?.cancel()
                if down {
                    MKXPRuntime.send(code, down: true)
                } else {
                    // A quick tap must last at least one RGSS input poll.
                    release = Task {
                        try? await Task.sleep(for: .milliseconds(40))
                        if !Task.isCancelled { MKXPRuntime.send(code, down: false) }
                    }
                }
            }
    }
}
#endif
