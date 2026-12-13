import Foundation
import ReelCore
import ReelEngine

struct EmbeddedSubtitleTrack: Sendable {
    let store: PacketStore
    let parameters: CodecParameters
    let format: SubtitleFormat
    let matroska: Bool
    let title: String?
    let language: String?
    let origin: MediaTime
    let source: MediaSource
    let cssPath: URL?

    func decoder() throws -> SubtitleDecoder {
        try SubtitleDecoder(parameters: parameters, fileName: source.displayFileName, title: title, language: language)
    }

    static let lookBehind = MediaTime.seconds(8)

    /// Keep A/V streams enabled so an absent or very sparse subtitle cannot
    /// make one av_read_frame skip directly to EOF. Bound malformed timestamps too.
    static func window(in reader: ReelEngine.MediaSource, stream: Int, at target: MediaTime,
                       origin: MediaTime) throws -> [Packet] {
        let start = max(origin, target - lookBehind)
        try reader.seek(toKeyframe: start)
        let limit = target + .milliseconds(500)
        var packets: [Packet] = []
        let initialBytes = reader.bytesRead
        for _ in 0..<4_096 {
            try Task.checkCancellation()
            guard reader.bytesRead - initialBytes < 16 << 20, let packet = try reader.readPacket() else { break }
            if packet.streamIndex == reader.videoStreamIndex, let time = packet.time, time > limit { break }
            if packet.streamIndex == stream { packets.append(packet) }
        }
        return packets
    }
}

/// Confined to the subtitle actor. A cursor follows the existing demuxer's
/// packet store. Each discontinuity starts with fresh codec and palette state.
final class EmbeddedSubtitleStream {
    let track: EmbeddedSubtitleTrack
    private var cursor: PacketStore.Cursor
    private var decoder: SubtitleDecoder
    private var events: [SubtitleTextEvent] = []
    private var orders: [Int?] = []
    private(set) var timeline = BitmapSubtitleTimeline()
    private var dirty = true
    private var lastReset: MediaTime
    private(set) var backfilledEpoch: UInt64?

    init(_ track: EmbeddedSubtitleTrack) throws {
        self.track = track
        lastReset = track.store.playhead
        decoder = try track.decoder()
        cursor = track.store.audioCursor(streamIndex: track.parameters.streamIndex, at: .init(microseconds: .min))
    }

    func reset(with prefix: [Packet]? = nil) throws {
        lastReset = track.store.playhead
        decoder = try track.decoder()
        cursor = track.store.audioCursor(streamIndex: track.parameters.streamIndex, at: .init(microseconds: .min))
        events.removeAll()
        orders.removeAll()
        timeline = BitmapSubtitleTimeline()
        dirty = true
        backfilledEpoch = prefix == nil ? nil : cursor.epoch
        if let prefix { for packet in prefix { consume(packet) } }
    }

    func consume(_ packet: Packet) {
        if decoder.isBitmap {
            guard var set = try? decoder.decodeBitmap(packet) else { return }
            if set.start >= track.origin {
                set.start -= track.origin
                set.end = set.end.map { max(set.start, $0 - track.origin) }
            }
            timeline.insert(set)
            return
        }
        // Matroska ASS BlockDuration is authoritative, even for zero-length events.
        if track.matroska, track.format == .ass, packet.rawDuration <= 0 { return }
        let source = SubtitleSourcePacket(packet)
        guard let update = try? decoder.decodeText(source) else { return }
        switch update {
        case .added(let added):
            let order = track.format == .ass ? ContainerSubtitleLoader.parseMatroskaASSReadOrder(from: source.data) : nil
            events.append(contentsOf: added)
            orders.append(contentsOf: repeatElement(order, count: added.count))
        case .replaced(let replaced, _):
            events = replaced
            orders = Array(repeating: nil, count: replaced.count)
        }
        dirty = true
    }

    func textSpec() -> EmbeddedTextTrackSpec? {
        guard !decoder.isBitmap else { return nil }
        let normalized = ContainerSubtitleLoader.normalizeEmbeddedTextEvents(events, readOrders: orders, shiftOrigin: track.origin)
        return EmbeddedTextTrackSpec(header: decoder.header, format: track.format, events: normalized)
    }

    /// Return a new ASS snapshot only when the set of cues changed.
    func readAvailable() throws -> EmbeddedTextTrackSpec? {
        // SubtitleDecoder retains text packets for charset fallback. Periodically
        // rebuild from the store's sliding window so history stays bounded.
        if !decoder.isBitmap, track.store.playhead - lastReset > track.store.limits.behind + .seconds(30) {
            try reset()
        }
        while !Task.isCancelled {
            switch track.store.next(&cursor) {
            case .packet(let packet):
                consume(packet)
            case .invalidated:
                try reset()
            case .needMore, .endOfStream:
                if decoder.isBitmap {
                    timeline.prune(before: track.store.playhead - track.store.limits.behind - track.origin)
                    return nil
                }
                guard dirty else { return nil }
                dirty = false
                return textSpec()
            }
        }
        return nil
    }
}
