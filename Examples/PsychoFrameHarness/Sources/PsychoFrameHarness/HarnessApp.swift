import AppKit
import PsychoFrame
import SwiftUI

/// Testing and inspection harness for PsychoFrame. It is not a general-purpose media player.
struct HarnessApp: App {
    @NSApplicationDelegateAdaptor(HarnessDelegate.self) private var delegate

    var body: some Scene {
        Window("PsychoFrame Harness", id: "main") {
            Workspace(session: delegate.session)
                .frame(minWidth: 960, minHeight: 600)
                .navigationTitle(delegate.session.filename)
                .navigationSubtitle(HarnessDelegate.purpose)
                .preferredColorScheme(.dark)
                .onDisappear { delegate.session.close() }
        }
        .defaultSize(width: 1280, height: 780)
        // No toolbar: a toolbar view would take every click in the strip where `TopBar` draws.
        .windowStyle(.hiddenTitleBar)
        .commands { HarnessCommands(session: delegate.session) }
    }
}

@MainActor
final class HarnessDelegate: NSObject, NSApplicationDelegate {
    static let purpose = "Testing & Inspection Harness Only"
    /// Media paths given on the command line, opened once the app finishes launching.
    static var launchURLs: [URL] = []

    let session = Session()
    private let keys = KeyRouter()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Volatile registrations, never written to disk. The View menu gets one Full Screen item
        // (ours, Control-Command-F). Hover tips replace the system tooltip, which would repeat
        // their text a second later; `.help` stays on every control for VoiceOver.
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false, "NSInitialToolTipDelay": 86_400_000])
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.appearance = NSAppearance(named: .darkAqua)
        keys.install(for: session)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Self.launchURLs.isEmpty {
            session.open(Self.launchURLs)
            Self.launchURLs = []
        }
    }

    /// Finder "Open With", Dock drops and `open -a` deliver files here.
    func application(_ application: NSApplication, open urls: [URL]) {
        session.open(urls.filter(\.isFileURL))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    static func showAbout() {
        let credits = NSAttributedString(
            string: "\(purpose). Not a general-purpose media player.\n"
                + "Exercises the PsychoFrame library: geometry, subtitles, DVD, Blu-ray and telemetry.",
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                         .foregroundColor: NSColor.secondaryLabelColor]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "PsychoFrame Harness",
            .applicationVersion: "PsychoFrame \(PsychoFrame.version) (\(PsychoFrame.buildFlavor.rawValue.uppercased()))",
            .credits: credits,
        ])
    }

    static func toggleFullScreen() {
        (NSApp.mainWindow ?? NSApp.keyWindow)?.toggleFullScreen(nil)
    }
}

struct HarnessCommands: Commands {
    let session: Session

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About PsychoFrame Harness") { HarnessDelegate.showAbout() }
        }
        CommandGroup(replacing: .newItem) {
            Button("Open Media…") { session.choose(.media) }
                .keyboardShortcut("o")
            Button("Open Disc…") { session.choose(.disc) }
                .keyboardShortcut("o", modifiers: [.shift, .command])
            Divider()
            Button("Load Subtitle File…") { session.choose(.subtitle) }
                .disabled(!session.loaded || session.mock)
            Button("Attach External Audio…") { session.choose(.audio) }
                .disabled(!session.loaded || session.mock)
        }
        CommandGroup(before: .toolbar) {
            Button(session.showInspector ? "Hide Inspector" : "Show Inspector") {
                withAnimation(.smooth(duration: 0.45)) { session.showInspector.toggle() }
            }
            .keyboardShortcut("i")
            Button("Toggle Full Screen") { HarnessDelegate.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [.control, .command])
            Divider()
            Button("Zoom In") { session.zoom(by: Session.zoomStep) }
                .keyboardShortcut("+")
                .disabled(session.player.viewportTransform.zoom >= Session.maxZoom)
            Button("Zoom Out") { session.zoom(by: -Session.zoomStep) }
                .keyboardShortcut("-")
                .disabled(session.player.viewportTransform.zoom <= 1)
            Button("Actual Size") { session.resetZoom() }
                .keyboardShortcut("0")
            Divider()
            item(.cycleCrop)
            item(.deinterlace).disabled(!session.loaded || session.rawDecode)
            item(.overlays)
            Divider()
        }
        CommandMenu("Playback") {
            Button(session.player.playbackState == .playing ? "Pause" : "Play") { session.togglePlayPause() }
                .keyboardShortcut(PlayerShortcut.playPause.key, modifiers: [])
                .disabled(!transportReady)
            Divider()
            transport(.stepBackward, .stepForward)
            Divider()
            transport(.seekBackward, .seekForward, .nudgeBackward, .nudgeForward)
            Divider()
            transport(.previousKeyframe, .nextKeyframe, .jump)
            Divider()
            transport(.slower, .faster, .normalSpeed)
            Divider()
            transport(.volumeUp, .volumeDown, .mute, .subtitles)
        }
    }

    /// Also false behind a sheet or alert, so single-key equivalents cannot act behind it.
    private var transportReady: Bool {
        session.loaded && !session.loading && !session.testing && !session.mock
            && !session.showJump && session.capture == nil && session.error == nil
    }

    private func item(_ shortcut: PlayerShortcut) -> some View {
        Button(shortcut.title) { shortcut.perform(on: session) }
            .keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
    }

    private func transport(_ shortcuts: PlayerShortcut...) -> some View {
        ForEach(shortcuts, id: \.self) { shortcut in
            item(shortcut).disabled(!transportReady)
        }
    }
}
