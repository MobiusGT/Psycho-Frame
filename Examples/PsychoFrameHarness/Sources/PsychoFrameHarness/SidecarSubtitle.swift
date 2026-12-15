import Foundation
import ReelEngine

/// Turns a dropped `.ass`, `.ssa`, `.srt` or `.vtt` file into one in-memory ASS script for a live slot.
/// Decoding goes through the engine's sidecar loader, so charset fallback matches embedded tracks.
enum SidecarSubtitle {
    static let extensions = ["ass", "ssa", "srt", "vtt"]

    static func accepts(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    @concurrent
    static func assScript(from url: URL) async throws -> String {
        let loaded = try ExternalSubtitleLoader.load(url)
        guard !loaded.events.isEmpty else { throw HarnessError("\(url.lastPathComponent) has no subtitle events.") }
        return script(header: loaded.header, events: loaded.events)
    }

    /// Decoder events carry `Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text` (ReadOrder dropped).
    static func script(header: String, events: [SubtitleTextEvent]) -> String {
        var text = header.hasSuffix("\n") ? header : header + "\n"
        if !text.contains("[Events]") {
            text += "\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
        }
        for event in events {
            guard let comma = event.fields.firstIndex(of: ",") else { continue }
            let layer = event.fields[..<comma]
            let rest = event.fields[event.fields.index(after: comma)...]
            text += "Dialogue: \(layer),\(stamp(event.start.milliseconds)),\(stamp(event.end.milliseconds)),\(rest)\n"
        }
        return text
    }

    /// ASS timestamps are `H:MM:SS.cc` (centiseconds).
    static func stamp(_ milliseconds: Double) -> String {
        let centiseconds = Int((max(0, milliseconds) / 10).rounded())
        return String(format: "%d:%02d:%02d.%02d", centiseconds / 360_000, centiseconds / 6_000 % 60,
                      centiseconds / 100 % 60, centiseconds % 100)
    }
}
