import AppKit
import SwiftUI

/// Single-key player shortcuts. The menu bar shows them; `KeyRouter` handles them first so a
/// focused text field or editor always receives its own typing.
enum PlayerShortcut: CaseIterable {
    case playPause, stepBackward, stepForward
    case seekBackward, seekForward, nudgeBackward, nudgeForward, previousKeyframe, nextKeyframe
    case slower, faster, normalSpeed
    case volumeUp, volumeDown, mute, subtitles
    case cycleCrop, deinterlace, overlays, jump

    var title: String {
        switch self {
        case .playPause: "Play or Pause"
        case .stepBackward: "Step Back 1 Frame"
        case .stepForward: "Step Forward 1 Frame"
        case .seekBackward: "Back 5 Seconds"
        case .seekForward: "Forward 5 Seconds"
        case .nudgeBackward: "Back 1 Second"
        case .nudgeForward: "Forward 1 Second"
        case .previousKeyframe: "Previous Keyframe"
        case .nextKeyframe: "Next Keyframe"
        case .slower: "Slower"
        case .faster: "Faster"
        case .normalSpeed: "Normal Speed"
        case .volumeUp: "Volume Up"
        case .volumeDown: "Volume Down"
        case .mute: "Mute"
        case .subtitles: "Show or Hide Subtitles"
        case .cycleCrop: "Cycle Crop Mode"
        case .deinterlace: "Toggle Deinterlace"
        case .jump: "Go to Frame or Timecode…"
        case .overlays: "Safe Area and Subtitle Bounds"
        }
    }

    var key: KeyEquivalent {
        switch self {
        case .playPause: .space
        case .stepBackward: ","
        case .stepForward: "."
        case .seekBackward, .nudgeBackward, .previousKeyframe: .leftArrow
        case .seekForward, .nudgeForward, .nextKeyframe: .rightArrow
        case .slower: "["
        case .faster: "]"
        case .normalSpeed: "\\"
        case .volumeUp: .upArrow
        case .volumeDown: .downArrow
        case .mute: "m"
        case .subtitles: "s"
        case .cycleCrop: "c"
        case .deinterlace: "d"
        case .jump: "j"
        case .overlays: "g"
        }
    }

    var modifiers: EventModifiers {
        switch self {
        case .nudgeBackward, .nudgeForward: .shift
        case .previousKeyframe, .nextKeyframe: .option
        default: []
        }
    }

    /// The key as the menu bar prints it, for hover tips.
    var display: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        let name = switch key {
        case .space: "Space"
        case .leftArrow: "←"
        case .rightArrow: "→"
        case .upArrow: "↑"
        case .downArrow: "↓"
        default: String(key.character).uppercased()
        }
        return text + name
    }

    /// Transport keys need loaded media; view keys work on an empty stage too.
    var needsMedia: Bool {
        switch self {
        case .cycleCrop, .overlays: false
        default: true
        }
    }

    @MainActor
    func perform(on session: Session) {
        guard !session.testing, !session.showJump, session.capture == nil, session.error == nil,
              !needsMedia || (session.loaded && !session.loading && !session.busy && !session.mock) else { return }
        switch self {
        case .playPause: session.togglePlayPause()
        case .stepBackward: session.stepFrames(-1)
        case .stepForward: session.stepFrames(1)
        case .seekBackward: session.jumpSeconds(-5)
        case .seekForward: session.jumpSeconds(5)
        case .nudgeBackward: session.jumpSeconds(-1)
        case .nudgeForward: session.jumpSeconds(1)
        case .previousKeyframe: session.jumpKeyframe(.backward)
        case .nextKeyframe: session.jumpKeyframe(.forward)
        case .slower: session.stepSpeed(-1)
        case .faster: session.stepSpeed(1)
        case .normalSpeed: session.setPlaybackRate(1)
        case .volumeUp: session.adjustVolume(by: Session.volumeStep)
        case .volumeDown: session.adjustVolume(by: -Session.volumeStep)
        case .mute: session.toggleMute()
        case .subtitles: session.toggleSubtitles()
        case .cycleCrop: session.cycleCrop()
        case .deinterlace: session.toggleDeinterlace()
        case .jump: session.jump()
        case .overlays: session.toggleOverlays()
        }
    }

    static func match(characters: String?, flags: NSEvent.ModifierFlags) -> PlayerShortcut? {
        guard let characters, characters.count == 1 else { return nil }
        let typed = characters.lowercased()
        return allCases.first { String($0.key.character) == typed && $0.flags == flags }
    }

    var flags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.command) { flags.insert(.command) }
        return flags
    }

    /// Every key and modifier pair must be unique, or one menu item would shadow another.
    static var bindingsAreUnique: Bool {
        Set(allCases.map { "\($0.key.character)|\($0.modifiers.rawValue)" }).count == allCases.count
    }
}

/// Routes player keys before AppKit's menu key equivalents see them.
@MainActor
final class KeyRouter {
    private var monitor: Any?

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func install(for session: Session) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak session] event in
            guard let session else { return event }
            return Self.route(event, to: session)
        }
    }

    private static func route(_ event: NSEvent, to session: Session) -> NSEvent? {
        guard let window = event.window, window.isKeyWindow, !(window is NSPanel),
              window.attachedSheet == nil, NSApp.modalWindow == nil, session.capture == nil else { return event }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if flags == .command, event.charactersIgnoringModifiers == "=" {
            // Command-Equals is the unshifted Command-Plus on most layouts.
            session.zoom(by: Session.zoomStep)
            return nil
        }
        guard let shortcut = PlayerShortcut.match(characters: event.charactersIgnoringModifiers, flags: flags) else {
            return event
        }
        if let editor = window.firstResponder as? NSTextView, editor.isEditable {
            // Deliver the key to the editor directly, so the single-key menu equivalent cannot take it.
            editor.keyDown(with: event)
            return nil
        }
        shortcut.perform(on: session)
        return nil
    }
}
