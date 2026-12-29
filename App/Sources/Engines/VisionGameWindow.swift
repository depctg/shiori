// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

#if os(visionOS)
import GameController
import SwiftUI

/// Keep the controls outside the content bounds so uniform resizing preserves
/// the game's aspect ratio, including games that change resolution at startup.
@MainActor
final class VisionGameScene {
    static let shared = VisionGameScene()
    private(set) weak var scene: UIWindowScene?
    private weak var games: GameLibrary?
    private var appID: UInt32?
    private var aspect: CGFloat = 16.0 / 9

    func attach(_ scene: UIWindowScene, games: GameLibrary, appID: UInt32) {
        guard self.scene !== scene, games.runningGameAppID == appID else { return }
        self.scene = scene
        self.games = games
        self.appID = appID
        let center = NotificationCenter.default
        center.removeObserver(self)
        // Closing the system window can disconnect the scene without SwiftUI
        // removing the underlying view while SDL runs its nested event loop.
        center.addObserver(self, selector: #selector(disconnected), name: UIScene.didDisconnectNotification, object: scene)
        center.addObserver(self, selector: #selector(renPySize), name: Notification.Name("ShioriGameSize"), object: nil)
        resize()
        games.attachGameScene(scene)
    }

    @objc private func disconnected() {
        NotificationCenter.default.removeObserver(self)
        if let appID { games?.closeGameWindow(appID: appID) }
        // The system can tear down the game view before its leave callback runs.
        ControllerInput.gameReceiver = nil
        scene = nil
        appID = nil
        aspect = 16.0 / 9
        LaptopPad.shared.game = nil
    }

    @objc private func renPySize(_ note: Notification) {
        if let size = note.object as? CGSize { update(size) }
    }

    func update(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size.width / size.height != aspect else { return }
        aspect = size.width / size.height
        resize()
    }

    private func resize() {
        guard let scene else { return }
        func size(_ width: CGFloat) -> CGSize { CGSize(width: width, height: width / aspect) }
        scene.requestGeometryUpdate(UIWindowScene.GeometryPreferences.Vision(
            size: size(max(640, scene.coordinateSpace.bounds.width)),
            minimumSize: size(640), maximumSize: size(3840), resizingRestrictions: .uniform))
    }
}

struct VisionGameWindow: View {
    let appID: UInt32
    @Environment(GameLibrary.self) private var games
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black
            if let session = games.artemisSession ?? games.kirikiriSession ?? games.siglusSession
                ?? games.lucaSession ?? games.catSystemSession, session.appID == appID {
                CoveredGame(art: session.cover) { firstFrame in
                    if games.artemisSession != nil {
                        ArtemisGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.artemisSession = nil }
                    } else if games.kirikiriSession != nil {
                        ShioriKrkrGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.kirikiriSession = nil }
                    } else if games.siglusSession != nil {
                        SiglusGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.siglusSession = nil }
                    } else if games.lucaSession != nil {
                        LucaGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.lucaSession = nil }
                    } else {
                        CatSystemGameView(gameFolder: session.folder, onFirstFrame: firstFrame) { games.catSystemSession = nil }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .handlesGameControllerEvents(matching: .gamepad)
        .background {
            GameSceneReader { windowScene in
                VisionGameScene.shared.attach(windowScene, games: games, appID: appID)
            }
        }
        .onGeometryChange(for: CGSize.self, of: \.size) { LaptopPad.shared.area = $0 }
        .ornament(visibility: .visible, attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            Group {
                if games.record(for: appID)?.engine?.engine == RPGMaker.id {
                    MKXPControls().glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 34))
                } else {
                    GameControls(renPy: games.record(for: appID)?.engine?.engine == "renpy")
                }
            }
                .padding(.top, 24)
                .handlesGameControllerEvents(matching: .gamepad)
        }
        .onChange(of: games.runningGameAppID) { _, current in
            if current != appID { dismiss() }
        }
    }
}

private struct GameControls: View {
    let renPy: Bool
    private let pad = LaptopPad.shared

    var body: some View {
        HStack(spacing: 12) {
            Button("Skip", systemImage: "forward.fill") { renPy ? shiori_vision_control(1) : pad.skip() }
            Button("Auto", systemImage: "play.fill") { renPy ? shiori_vision_control(2) : pad.auto() }
            Button("Backlog", systemImage: "text.alignleft") { renPy ? shiori_vision_control(3) : pad.backlog() }
            Button(pad.secondaryControl.title, systemImage: pad.secondaryControl.symbol) {
                renPy ? shiori_vision_control(0) : pad.secondaryClick()
            }
            Divider().frame(height: 32)
            Button("Leave", systemImage: "rectangle.portrait.and.arrow.right") {
                renPy ? shiori_vision_control(4) : pad.leave()
            }
        }
        .labelStyle(.titleAndIcon)
        .padding(12)
        .glassBackgroundEffect(in: Capsule())
    }
}

/// Resolve this window's scene even when the library is also in the foreground.
private struct GameSceneReader: UIViewRepresentable {
    let attached: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.attached = attached
        return view
    }

    func updateUIView(_ uiView: Reader, context: Context) {}

    final class Reader: UIView {
        var attached: ((UIWindowScene) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let scene = window?.windowScene else { return }
                attached?(scene)
            }
        }
    }
}
#endif
