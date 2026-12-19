import CoreMedia
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// Direction used when searching for a keyframe relative to a presentation timestamp.
public enum KeyframeSearchDirection: Sendable, Hashable, CaseIterable {
    /// Last keyframe at or before the target PTS.
    case backward
    /// First keyframe at or after the target PTS.
    case forward
    /// Closest keyframe by absolute PTS distance (ties break toward the earlier keyframe).
    case nearest
}

/// One demuxed video packet entry in presentation order (zero decode).
public struct VideoPacketEntry: Sendable, Hashable, Codable {
    /// 0-based frame number in presentation order.
    public let frameIndex: Int
    /// Presentation timestamp in stream ticks.
    public let pts: Int64
    /// Decode timestamp in stream ticks.
    public let dts: Int64
    /// Packet duration in stream ticks.
    public let duration: Int64
    /// True for a keyframe (random access point).
    public let isKeyframe: Bool
    /// Raw FFmpeg packet flags (`AV_PKT_FLAG_*`).
    public let flags: Int32

    /// Compressed packet length in bytes, or zero for an unmeasured entry.
    public let byteSize: Int
    /// Demuxer classification, unknown for non-key packets without coding evidence.
    public let pictType: VideoPictureType
    /// Origin of the selected presentation timestamp.
    public let timestampProvenance: TimestampProvenance

    /// Creates an entry.
    public init(frameIndex: Int, pts: Int64, dts: Int64, duration: Int64, isKeyframe: Bool, flags: Int32,
                byteSize: Int = 0, pictType: VideoPictureType? = nil, timestampProvenance: TimestampProvenance = .pts) {
        self.frameIndex = frameIndex
        self.pts = pts
        self.dts = dts
        self.duration = duration
        self.isKeyframe = isKeyframe
        self.flags = flags
        self.byteSize = byteSize
        self.pictType = pictType ?? (isKeyframe ? .i : .unknown)
        self.timestampProvenance = timestampProvenance
    }
}

/// Presentation-ordered video packet and keyframe index built without decoding.
public struct VideoPacketIndex: Sendable, Hashable, Codable {
    /// Every video packet in presentation order.
    public let entries: [VideoPacketEntry]
    /// Stream time base.
    public let timebase: Rational
    /// First presentation timestamp of the stream, the zero of the normalized timeline.
    public let startTimePTS: Int64
    /// Frame indices of the keyframes, ascending.
    public let keyframeIndices: [Int]
    /// True when packet durations vary (VFR).
    public let isVariableFrameRate: Bool

    /// Creates an index from presentation-ordered entries.
    public init(
        entries: [VideoPacketEntry],
        timebase: Rational,
        startTimePTS: Int64,
        keyframeIndices: [Int],
        isVariableFrameRate: Bool
    ) {
        self.entries = entries
        self.timebase = timebase
        self.startTimePTS = startTimePTS
        self.keyframeIndices = keyframeIndices
        self.isVariableFrameRate = isVariableFrameRate
    }

    /// Number of frames.
    public var count: Int { entries.count }
    /// True when the index has no frames.
    public var isEmpty: Bool { entries.isEmpty }

    /// Exact O(1) lookup by presentation-order frame index.
    public func entry(atFrameIndex index: Int) -> VideoPacketEntry? {
        guard entries.indices.contains(index) else { return nil }
        return entries[index]
    }

    /// Exact O(log n) lookup for the frame whose PTS is closest to `pts`.
    public func nearestFrame(toPTS pts: Int64) -> VideoPacketEntry? {
        guard !entries.isEmpty else { return nil }
        let idx = lowerBound(pts: pts)
        if idx == 0 { return entries[0] }
        if idx == entries.count { return entries[entries.count - 1] }
        let prev = entries[idx - 1]
        let next = entries[idx]
        let prevDist = Int128(pts) - Int128(prev.pts)
        let nextDist = Int128(next.pts) - Int128(pts)
        return prevDist <= nextDist ? prev : next
    }

    /// Exact O(log n) lookup snapping a normalized timeline offset in milliseconds (relative to
    /// `startTimePTS`) to the nearest presentation-order video frame.
    public func snapToNearestFrame(ms: Double) -> VideoPacketEntry? {
        guard ms.isFinite, timebase.num > 0, timebase.den > 0, !entries.isEmpty else { return nil }
        let deltaDouble = (ms * Double(timebase.den)) / (Double(timebase.num) * 1_000.0)
        guard deltaDouble.isFinite else { return nil }
        let clampedDelta = Int64(clamping: Int128(deltaDouble.rounded()))
        let targetPTS = Int64(clamping: Int128(startTimePTS) + Int128(clampedDelta))
        return nearestFrame(toPTS: targetPTS)
    }

    /// Exact O(log k) lookup for a keyframe relative to `pts`.
    public func nearestKeyframe(
        toPTS pts: Int64,
        direction: KeyframeSearchDirection = .backward
    ) -> VideoPacketEntry? {
        guard !keyframeIndices.isEmpty else { return nil }
        let idx = keyframeLowerBound(pts: pts)
        switch direction {
        case .forward:
            return idx < keyframeIndices.count ? entries[keyframeIndices[idx]] : nil
        case .backward:
            if idx < keyframeIndices.count, entries[keyframeIndices[idx]].pts == pts {
                return entries[keyframeIndices[idx]]
            }
            return idx > 0 ? entries[keyframeIndices[idx - 1]] : nil
        case .nearest:
            if idx == 0 { return entries[keyframeIndices[0]] }
            if idx == keyframeIndices.count { return entries[keyframeIndices[keyframeIndices.count - 1]] }
            let prev = entries[keyframeIndices[idx - 1]]
            let next = entries[keyframeIndices[idx]]
            let prevDist = Int128(pts) - Int128(prev.pts)
            let nextDist = Int128(next.pts) - Int128(pts)
            return prevDist <= nextDist ? prev : next
        }
    }

    /// Exact `RationalTime` for an indexed entry.
    public func rationalTime(for entry: VideoPacketEntry) -> RationalTime {
        RationalTime(rawPTS: entry.pts, startPTS: startTimePTS, timebase: timebase)
    }

    /// Converts an arbitrary `CMTime` (raw stream time) to stream timebase ticks, rounded half away from zero.
    func ticks(forRawCMTime time: CMTime) -> Int64? {
        guard time.isNumeric, time.timescale > 0, timebase.num > 0, timebase.den > 0 else { return nil }
        let numerator = Int128(time.value) * Int128(timebase.den)
        let denominator = Int128(time.timescale) * Int128(timebase.num)
        guard denominator > 0 else { return nil }
        let half = denominator / 2
        let rounded = numerator >= 0 ? (numerator + half) / denominator : (numerator - half) / denominator
        return Int64(clamping: rounded)
    }

    private func lowerBound(pts: Int64) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].pts < pts { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func keyframeLowerBound(pts: Int64) -> Int {
        var low = 0
        var high = keyframeIndices.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[keyframeIndices[mid]].pts < pts { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// Builds a ``VideoPacketIndex`` by demuxing packets without decoding.
public enum VideoPacketIndexer {
    static func timestamp(pts: Int64?, dts: Int64?) -> (Int64, TimestampProvenance) {
        if let pts { return (pts, .pts) }
        if let dts { return (dts, .dtsFallback) }
        return (0, .zeroFallback)
    }

    private struct RawEntry {
        let byteSize: Int
        let provenance: TimestampProvenance
        let decodeOrder: Int
        let pts: Int64
        let dts: Int64
        let duration: Int64
        let isKeyframe: Bool
        let flags: Int32

        init(_ packet: Packet, decodeOrder: Int) {
            self.decodeOrder = decodeOrder
            byteSize = packet.size
            (pts, provenance) = VideoPacketIndexer.timestamp(pts: packet.rawPTS, dts: packet.rawDTS)
            dts = packet.rawDTS ?? pts
            duration = packet.rawDuration
            isKeyframe = packet.isKeyframe
            flags = packet.rawFlags
        }
    }

    /// Short clips can already be completely resident at first presentation.
    /// Never wait for more packets or traverse an unbounded cache during open.
    @concurrent
    static func cached(_ store: PacketStore, parameters: CodecParameters) async -> VideoPacketIndex? {
        guard store.isAtEndOfFile, store.epoch == 0, var cursor = store.videoCursorAtStart() else { return nil }
        var raw: [RawEntry] = []
        while raw.count <= 512 {
            switch store.next(&cursor) {
            case .packet(let packet): raw.append(RawEntry(packet, decodeOrder: raw.count))
            case .endOfStream: return finish(raw, timebase: parameters.timeBase, streamStart: parameters.startPTS)
            default: return nil
            }
        }
        return nil
    }

    /// Performs a zero-decode `libavformat` packet scan over the primary video stream.
    @concurrent
    public static func index(_ source: MediaSource) async throws -> VideoPacketIndex {
        try await PsychoFrameTools.withReader(source) { reader in
            try scan(reader)
        }
    }

    private static func scan(_ reader: ReelEngine.MediaSource) throws -> VideoPacketIndex {
        guard let videoIndex = reader.videoStreamIndex,
              let stream = reader.stream(videoIndex)?.pointee else {
            throw EngineError.noPlayableStream
        }
        for idx in 0..<reader.streamCount where idx != videoIndex {
            reader.stream(idx)?.pointee.discard = AVDISCARD_ALL
        }
        let timebase = Rational(stream.time_base.num, stream.time_base.den)
        var raw: [RawEntry] = []
        if stream.nb_frames > 0, stream.nb_frames < 1_000_000 {
            raw.reserveCapacity(Int(stream.nb_frames))
        }
        var decodeOrder = 0
        while let packet = try reader.readPacket() {
            if decodeOrder & 0xFF == 0 { try Task.checkCancellation() }
            guard packet.streamIndex == videoIndex else { continue }
            raw.append(RawEntry(packet, decodeOrder: decodeOrder))
            decodeOrder += 1
        }
        try Task.checkCancellation()
        let streamStart = stream.start_time == reel_av_nopts() ? nil : stream.start_time
        return finish(raw, timebase: timebase, streamStart: streamStart)
    }

    private static func finish(_ packets: [RawEntry], timebase: Rational, streamStart: Int64?) -> VideoPacketIndex {
        var raw = packets
        raw.sort { lhs, rhs in
            if lhs.pts != rhs.pts { return lhs.pts < rhs.pts }
            if lhs.dts != rhs.dts { return lhs.dts < rhs.dts }
            return lhs.decodeOrder < rhs.decodeOrder
        }
        var entries: [VideoPacketEntry] = []
        entries.reserveCapacity(raw.count)
        var keyframeIndices: [Int] = []
        var lastKnownDuration: Int64 = 0
        for idx in raw.indices {
            let item = raw[idx]
            let duration: Int64
            if item.duration > 0 {
                duration = item.duration
            } else if idx + 1 < raw.count, raw[idx + 1].pts > item.pts {
                duration = raw[idx + 1].pts - item.pts
            } else {
                duration = lastKnownDuration
            }
            if duration > 0 { lastKnownDuration = duration }
            if item.isKeyframe { keyframeIndices.append(idx) }
            entries.append(VideoPacketEntry(
                frameIndex: idx,
                pts: item.pts,
                dts: item.dts,
                duration: duration,
                isKeyframe: item.isKeyframe,
                flags: item.flags,
                byteSize: item.byteSize,
                timestampProvenance: item.provenance
            ))
        }
        let startTimePTS = streamStart ?? entries.first?.pts ?? 0
        let isVFR = detectVFR(entries)
        return VideoPacketIndex(
            entries: entries,
            timebase: timebase,
            startTimePTS: startTimePTS,
            keyframeIndices: keyframeIndices,
            isVariableFrameRate: isVFR
        )
    }

    static func detectVFR(_ entries: [VideoPacketEntry]) -> Bool {
        guard entries.count >= 3 else { return false }
        var minDelta = Int64.max
        var maxDelta = Int64.min
        var positiveCount = 0
        for idx in 0..<(entries.count - 1) {
            let delta = entries[idx + 1].pts - entries[idx].pts
            guard delta > 0 else { continue }
            if delta < minDelta { minDelta = delta }
            if delta > maxDelta { maxDelta = delta }
            positiveCount += 1
        }
        guard positiveCount >= 2, minDelta > 0 else { return false }
        let spread = maxDelta - minDelta
        // Integer timebase quantization (e.g. 24 fps or 29.97 fps in 1/1000 ms ticks) causes +-1 tick deltas.
        if spread <= 1 { return false }
        return Double(spread) / Double(minDelta) > 0.02
    }
}

extension PsychoFrameTools {
    /// Performs a zero-decode `libavformat` packet scan returning a presentation-ordered frame and keyframe index.
    public static func indexVideoPackets(_ source: MediaSource) async throws -> VideoPacketIndex {
        try await VideoPacketIndexer.index(source)
    }
}
