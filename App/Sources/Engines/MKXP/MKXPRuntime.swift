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
    private static weak var surface: GameSurface?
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
        // mkxp-z's font scanner skips linked directories. Mount the merged
        // fonts from a private copy so Windows font installers cannot change base/.
        let fonts = root.appending(path: ".fonts")
        if let name = names.first(where: { $0.lowercased() == "fonts" }) {
            let source = root.appending(component: name).resolvingSymlinksInPath()
            let entries = (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
            for file in entries where ["ttf", "otf"].contains(file.pathExtension.lowercased()) {
                let original = file.resolvingSymlinksInPath()
                guard (try? original.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                try fm.createDirectory(at: fonts, withIntermediateDirectories: true)
                try fm.copyItem(at: original, to: fonts.appending(component: file.lastPathComponent))
            }
        }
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
        if fm.fileExists(atPath: fonts.path) { engine.setSharedFontsDirectory(fonts.path) }
        engine.setNetworkEnabled(false)
        engine.setCheatsEnabled(false)
        // A game packaged for mkxp-z can use modern Ruby with the XP or VX
        // graphics and data formats. Keep the original interpreter for RGSS releases.
        let classicRuby = index == 2 ? MKXP_RUBY_19 : MKXP_RUBY_18
        let usesMKXP = names.contains { $0.lowercased() == "mkxp.json" }
        engine.setActiveRubyVersion(usesMKXP ? MKXP_RUBY_31 : classicRuby)
        engine.setConfigOverlayJSON(String(decoding: overlay, as: UTF8.self))
        engine.setGameControllerCaptureEnabled(false)
        engine.setTouchMouseEnabled(true)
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
        engine.setGameRectChangedCallback({ x, y, width, height, _ in
            DispatchQueue.main.async {
                MKXPRuntime.attachWindow()
                let rect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(height))
                MKXPRuntime.surface?.viewport = rect
                #if os(visionOS)
                VisionGameScene.shared.update(rect.size)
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
        guard let parent = game.rootViewController else { return }
        let input = GameSurface(frame: parent.view.bounds)
        input.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.view.addSubview(input)
        surface = input
        #if os(visionOS)
        if let scene = VisionGameScene.shared.scene, game.windowScene !== scene { game.windowScene = scene }
        let interaction = GCEventInteraction()
        interaction.handledEventTypes = .gamepad
        game.addInteraction(interaction)
        game.makeKeyAndVisible()
        #else
        OrientationLock.set(.landscape, in: game.windowScene)
        // Leave the space between the control groups open for game touches.
        func add(_ controls: some View, leading: Bool) {
            let host = UIHostingController(rootView: controls)
            parent.addChild(host)
            host.sizingOptions = .intrinsicContentSize
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
            input.addSubview(host.view)
            let guide = input.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                leading ? host.view.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 8)
                        : host.view.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -8),
                host.view.centerYAnchor.constraint(equalTo: guide.bottomAnchor, constant: -72)
            ])
            host.didMove(toParent: parent)
        }
        add(MKXPControls.directions, leading: true)
        add(MKXPControls.actions, leading: false)
        #endif
    }

    /// The engine expects top-left window points and applies its own render scale.
    /// Keep one pointer for the whole drag. Never also send the touch to SDL.
    private final class GameSurface: UIView {
        var viewport = CGRect.zero
        private weak var pointer: UITouch?

        private func send(_ touch: UITouch, _ phase: MKXPPointerPhase) {
            let point = touch.location(in: window)
            api?.injectPointerEvent(Int32(point.x), Int32(point.y), phase)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard pointer == nil, let touch = touches.first(where: {
                $0.view === self && viewport.contains($0.location(in: window))
            }) else { return }
            pointer = touch
            send(touch, MKXP_POINTER_DOWN)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let pointer, touches.contains(pointer) else { return }
            send(pointer, MKXP_POINTER_MOVE)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let pointer, touches.contains(pointer) else { return }
            send(pointer, MKXP_POINTER_UP)
            self.pointer = nil
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let pointer, touches.contains(pointer) else { return }
            send(pointer, MKXP_POINTER_CANCEL)
            self.pointer = nil
        }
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
            Self.directions
            Self.actions
        }
        .padding(8)
    }

    static var directions: some View {
        HStack(spacing: 2) {
            key("chevron.left", 80)
            VStack(spacing: 2) {
                key("chevron.up", 82)
                key("chevron.down", 81)
            }
            key("chevron.right", 79)
        }
    }

    static var actions: some View {
        VStack {
            Button("Leave", systemImage: "rectangle.portrait.and.arrow.right") { MKXPRuntime.askToLeave() }
                .buttonStyle(.bordered)
            HStack { key("x.circle", 225); key("b.circle", 41); key("a.circle.fill", 40) }
        }
    }

    private static func key(_ symbol: String, _ code: Int32) -> some View {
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
