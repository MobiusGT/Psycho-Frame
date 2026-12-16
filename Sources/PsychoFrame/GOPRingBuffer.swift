import CoreMedia
import CoreVideo
import CReelDeps
import Dispatch
import Foundation
import IOSurface
import ReelCore
import ReelEngine
import Synchronization

/// Snapshot of current GOP ring buffer occupancy and limits.
public struct GOPRingBufferStats: Sendable, Hashable {
    /// Decoded frames currently held.
    public let frameCount: Int
    /// Pixel buffer bytes currently held.
    public let byteCount: Int
    /// Frame limit from ``PsychoFrameConfiguration/gopRingBufferMaxFrames``.
    public let maxFrames: Int
    /// Byte limit from ``PsychoFrameConfiguration/gopRingBufferMaxBytes``.
    public let maxBytes: Int
}

enum MemoryPressureLevel: Sendable, Hashable {
    case warning
    case critical
}

/// Memory-capped, presentation-ordered decoded frame ring buffer for `<5 ms` backward/forward
/// stepping and multi-frame neighborhood inspection while paused.
///
/// Unchecked Sendable: all mutable state lives inside `Mutex<State>`, and the optional
/// `DispatchSourceMemoryPressure` runs on a private serial queue and is cancelled in `deinit`.
final class GOPRingBuffer: @unchecked Sendable {
    struct Entry: Sendable {
        let decoded: DecodedFrame
        let pts: RationalTime
        let duration: RationalTime?
        let metadata: FrameMetadata
        let fieldOrder: FieldOrder
        let byteSize: Int

        func makeTappedFrame(colorOverride: ColorOverride?) -> TappedVideoFrame {
            let effective = metadata.color.applying(colorOverride)
            return TappedVideoFrame(
                pixelBuffer: decoded.pixelBuffer,
                pts: pts,
                duration: duration,
                metadata: metadata,
                effectiveColorMetadata: effective,
                decoderKind: decoded.decoder,
                generation: decoded.generation,
                fieldOrder: fieldOrder
            )
        }
    }

    private struct State {
        var entries: [Entry] = []
        var totalBytes: Int = 0
        var coversStartOfStream = false
        var coversEndOfStream = false
    }

    let maxFrames: Int
    let maxBytes: Int
    private let state = Mutex(State())
    private let pressureSource: (any DispatchSourceMemoryPressure)?

    init(maxFrames: Int, maxBytes: Int, monitorMemoryPressure: Bool = true) {
        self.maxFrames = max(1, maxFrames)
        self.maxBytes = max(0, maxBytes)
        if monitorMemoryPressure {
            let queue = DispatchQueue(label: "psychoframe.gop-ring.memory-pressure", qos: .utility)
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
            self.pressureSource = source
            source.setEventHandler { @Sendable [weak self] in
                guard let self, let flags = self.pressureSource?.data else { return }
                if flags.contains(.critical) {
                    self.handleMemoryPressure(.critical)
                } else if flags.contains(.warning) {
                    self.handleMemoryPressure(.warning)
                }
            }
            source.resume()
        } else {
            self.pressureSource = nil
        }
    }

    deinit {
        pressureSource?.cancel()
    }

    var stats: GOPRingBufferStats {
        state.withLock { s in
            GOPRingBufferStats(frameCount: s.entries.count, byteCount: s.totalBytes, maxFrames: maxFrames, maxBytes: maxBytes)
        }
    }

    /// Immediately releases every retained `CVPixelBuffer` (Pause -> Play, close, reopen, critical pressure).
    func evictAll() {
        state.withLock { s in
            s.entries.removeAll(keepingCapacity: false)
            s.totalBytes = 0
            s.coversStartOfStream = false
            s.coversEndOfStream = false
        }
    }

    /// Responds to macOS memory-pressure events (also callable directly by tests).
    func handleMemoryPressure(_ level: MemoryPressureLevel, anchorPTS: Int64? = nil) {
        switch level {
        case .critical:
            evictAll()
        case .warning:
            state.withLock { s in
                guard !s.entries.isEmpty else { return }
                let targetFrames = max(0, min(s.entries.count / 2, maxFrames / 2))
                let targetBytes = maxBytes / 2
                let anchor = anchorPTS ?? s.entries[s.entries.count / 2].pts.rawPTS
                enforceCaps(&s, frameLimit: targetFrames, byteLimit: targetBytes, anchorPTS: anchor)
            }
        }
    }

    /// Replaces the buffer with a single frame (e.g. immediately after open or seek).
    func seedSingle(_ entry: Entry, atStartOfStream: Bool = false) {
        state.withLock { s in
            s.entries.removeAll(keepingCapacity: true)
            s.totalBytes = 0
            s.coversStartOfStream = atStartOfStream
            s.coversEndOfStream = false
            guard entry.byteSize <= maxBytes else { return }
            s.entries = [entry]
            s.totalBytes = entry.byteSize
        }
    }

    /// Replaces the ring buffer with a contiguous presentation-ordered decoded window centered on `anchorPTS`.
    func replaceWindow(
        _ rawEntries: [Entry],
        anchorPTS: Int64,
        coversStartOfStream: Bool,
        coversEndOfStream: Bool
    ) {
        let sorted = deduplicatedSorted(rawEntries)
        state.withLock { s in
            s.entries = sorted
            s.totalBytes = sorted.reduce(0) { $0 + $1.byteSize }
            s.coversStartOfStream = coversStartOfStream
            s.coversEndOfStream = coversEndOfStream
            enforceCaps(&s, frameLimit: maxFrames, byteLimit: maxBytes, anchorPTS: anchorPTS)
        }
    }

    /// Returns the buffered frame at `rawPTS` (exact or closest within tolerance), if present.
    func entry(matchingRawPTS rawPTS: Int64, tolerance: Int64 = 1) -> Entry? {
        state.withLock { s in
            guard let idx = indexMatching(rawPTS: rawPTS, in: s.entries, tolerance: tolerance) else { return nil }
            return s.entries[idx]
        }
    }

    /// Steps by `delta` frames from `currentRawPTS` purely inside the ring buffer.
    /// Returns `.hit(entry)` on cache hit, `.clampedBoundary(entry)` when `delta` passes a known
    /// stream start/end boundary already in buffer, or `.miss` when a decode refill is required.
    enum StepLookup: Sendable {
        case hit(Entry)
        case clampedBoundary(Entry)
        case miss
    }

    func lookupStep(fromRawPTS currentRawPTS: Int64, delta: Int, tolerance: Int64 = 1) -> StepLookup {
        state.withLock { s in
            guard let idx = indexMatching(rawPTS: currentRawPTS, in: s.entries, tolerance: tolerance) else {
                return .miss
            }
            if delta == 0 { return .hit(s.entries[idx]) }
            let target = Int(clamping: Int128(idx) + Int128(delta))
            if s.entries.indices.contains(target) {
                return .hit(s.entries[target])
            }
            if target < 0, s.coversStartOfStream, let first = s.entries.first {
                return .clampedBoundary(first)
            }
            if target >= s.entries.count, s.coversEndOfStream, let last = s.entries.last {
                return .clampedBoundary(last)
            }
            return .miss
        }
    }

    /// Returns buffered frames within `[-radius ... +radius]` around `anchorRawPTS`, plus whether
    /// the full requested neighborhood is satisfied without needing a refill.
    func neighborhood(aroundRawPTS anchorRawPTS: Int64, radius: Int, tolerance: Int64 = 1) -> (entries: [Entry], complete: Bool) {
        let clampedRadius = min(max(0, radius), maxFrames - 1)
        return state.withLock { s in
            guard let center = indexMatching(rawPTS: anchorRawPTS, in: s.entries, tolerance: tolerance) else {
                return ([], false)
            }
            let left = min(center, clampedRadius)
            let right = min(s.entries.count - 1 - center, clampedRadius)
            let haveLeft = left >= min(clampedRadius, (maxFrames - 1) / 2) || s.coversStartOfStream
            let haveRight = right >= min(clampedRadius, maxFrames / 2) || s.coversEndOfStream
            return (Array(s.entries[(center - left)...(center + right)]), haveLeft && haveRight)
        }
    }

    /// Exact memory footprint of a `CVPixelBuffer` from `IOSurfaceGetAllocSize` (falling back to plane rows).
    static func byteSize(of pixelBuffer: CVReadOnlyPixelBuffer) -> Int {
        pixelBuffer.withUnsafeBuffer { buffer in
            if let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() {
                let alloc = IOSurfaceGetAllocSize(surface)
                if alloc > 0 { return alloc }
            }
            let planes = CVPixelBufferGetPlaneCount(buffer)
            if planes > 0 {
                var total = 0
                for plane in 0..<planes {
                    total += CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
                }
                return total
            }
            return CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
        }
    }

    private func deduplicatedSorted(_ entries: [Entry]) -> [Entry] {
        let sorted = entries.sorted { $0.pts.rawPTS < $1.pts.rawPTS }
        var unique: [Entry] = []
        unique.reserveCapacity(sorted.count)
        for entry in sorted {
            if let last = unique.last, last.pts.rawPTS == entry.pts.rawPTS {
                unique[unique.count - 1] = entry
            } else {
                unique.append(entry)
            }
        }
        return unique
    }

    private func indexMatching(rawPTS: Int64, in entries: [Entry], tolerance: Int64) -> Int? {
        guard !entries.isEmpty else { return nil }
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].pts.rawPTS < rawPTS { low = mid + 1 } else { high = mid }
        }
        var bestIndex: Int?
        var bestDistance = Int128.max
        for candidate in [low - 1, low] where entries.indices.contains(candidate) {
            let dist = abs(Int128(entries[candidate].pts.rawPTS) - Int128(rawPTS))
            if dist < bestDistance {
                bestDistance = dist
                bestIndex = candidate
            }
        }
        guard let bestIndex, bestDistance <= Int128(max(0, tolerance)) else { return nil }
        return bestIndex
    }

    private func enforceCaps(_ s: inout State, frameLimit: Int, byteLimit: Int, anchorPTS: Int64) {
        while !s.entries.isEmpty && (s.entries.count > frameLimit || s.totalBytes > byteLimit) {
            if s.entries.count == 1 {
                s.totalBytes = 0
                s.entries.removeAll()
                s.coversStartOfStream = false
                s.coversEndOfStream = false
                break
            }
            let firstDist = abs(Int128(anchorPTS) - Int128(s.entries.first!.pts.rawPTS))
            let lastDist = abs(Int128(s.entries.last!.pts.rawPTS) - Int128(anchorPTS))
            if firstDist >= lastDist {
                s.totalBytes -= s.entries.removeFirst().byteSize
                s.coversStartOfStream = false
            } else {
                s.totalBytes -= s.entries.removeLast().byteSize
                s.coversEndOfStream = false
            }
        }
    }
}

/// Decodes a contiguous presentation-order frame window for the GOP ring buffer without touching
/// `PlaybackEngine`'s active decoder or display layer.
enum GOPWindowDecoder {
    struct Request: Sendable {
        let source: MediaSource
        let dvdCSSLibraryPath: URL?
        let videoStreamIndex: Int
        let demuxer: Demuxer?
        let format: VideoFormat
        let parameters: CodecParameters
        let decoderPolicy: DecoderPolicy
        let deinterlaceEnabled: Bool
        let includeFrameDetails: Bool
        let timebase: Rational
        let startTimePTS: Int64
        let streamColor: ColorMetadata
        let streamChroma: AVChromaLocation
        let streamFieldOrder: FieldOrder
        let keyframePTS: Int64
        let windowStartPTS: Int64
        let windowEndPTS: Int64
        let maxFrames: Int
    }

    struct Result: Sendable {
        let entries: [GOPRingBuffer.Entry]
        let coversStartOfStream: Bool
        let coversEndOfStream: Bool
    }

    @concurrent
    static func decodeWindow(_ request: Request) async throws -> Result {
        let interrupt = ReadInterrupt()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try decodeSynchronously(request, interrupt: interrupt)
        } onCancel: {
            interrupt.abort()
        }
    }

    private static func decodeSynchronously(_ request: Request, interrupt: ReadInterrupt) throws -> Result {
        guard request.timebase.num > 0, request.timebase.den > 0 else {
            throw EngineError.noPlayableStream
        }
        let keyMedia = MediaTime(value: request.keyframePTS, timeBaseNum: request.timebase.num, timeBaseDen: request.timebase.den)
        let endMedia = MediaTime(value: request.windowEndPTS, timeBaseNum: request.timebase.num, timeBaseDen: request.timebase.den)

        let packetBatch = try collectPackets(request: request, keyMedia: keyMedia, endMedia: endMedia, interrupt: interrupt)
        try Task.checkCancellation()

        let collector = FrameCollector()
        let orderer = PresentationOrderer()
        let handler: DecodeHandler = { event in
            switch event {
            case .frame(let frame):
                orderer.receive(frame).forEach { collector.append($0) }
            case .failed(let pts, _, _, _), .dropped(let pts, _):
                orderer.fail(pts).forEach { collector.append($0) }
            }
        }

        let raw = request.decoderPolicy == .forceSoftwareRaw
        let swOptions = SoftwareVideoDecoder.Options(
            raw: raw,
            inspect: request.includeFrameDetails,
            poolAllocationThreshold: max(SoftwareVideoDecoder.poolAllocationThreshold, request.maxFrames + 12),
            measureTiming: false
        )
        let decoder: any VideoDecoding
        if !raw, request.format.isHardwareDecodeSupported {
            do {
                decoder = try VTVideoDecoder(format: request.format, inspect: request.includeFrameDetails, handler: handler)
            } catch {
                decoder = try SoftwareVideoDecoder(
                    parameters: request.parameters, format: request.format, options: swOptions, handler: handler
                )
            }
        } else {
            decoder = try SoftwareVideoDecoder(
                parameters: request.parameters, format: request.format, options: swOptions, handler: handler
            )
        }
        defer { decoder.invalidate() }

        var sawKeyframe = false
        var startKeyPTS: MediaTime?
        for packet in packetBatch.packets {
            try Task.checkCancellation()
            if !sawKeyframe {
                guard packet.isKeyframe else { continue }
                sawKeyframe = true
                startKeyPTS = packet.pts ?? packet.dts
            }
            let prepared = packetBatch.alreadyPrepared ? packet : request.format.prepare(packet)
            if let startKeyPTS, let pts = prepared.pts, pts < startKeyPTS,
               request.format.codec == .hevc, request.format.pictureFlags(prepared).isRASL {
                continue
            }
            let packetRawPTS = prepared.rawPTS ?? prepared.rawDTS ?? request.windowStartPTS
            let wantsOutput = packetRawPTS >= request.windowStartPTS && packetRawPTS <= request.windowEndPTS
            if !wantsOutput, packetRawPTS < request.windowStartPTS, request.format.isDisposable(prepared) {
                continue
            }
            if wantsOutput {
                orderer.expect(prepared.cmPTS)
            }
            try decoder.decode(prepared, generation: 1, output: wantsOutput)
            if let software = decoder as? SoftwareVideoDecoder {
                while software.pendingJobs > 8 {
                    try Task.checkCancellation()
                    Thread.sleep(forTimeInterval: 0.0005)
                }
            }
        }

        decoder.drainSynchronously()
        orderer.flush().forEach { collector.append($0) }
        try Task.checkCancellation()

        let decodedFrames = collector.takeAll()
        var entries: [GOPRingBuffer.Entry] = []
        entries.reserveCapacity(decodedFrames.count)
        let deinterlacer = request.deinterlaceEnabled ? Deinterlacer.shared : nil

        for rawFrame in decodedFrames {
            let sourceOrder = Deinterlacer.fieldOrder(of: rawFrame, stream: request.streamFieldOrder)
            var finalFrame = rawFrame
            if let deinterlacer, sourceOrder != .progressive {
                finalFrame = deinterlacer.process(rawFrame, stream: request.streamFieldOrder)
                finalFrame.details = rawFrame.details
                finalFrame.packetIsKeyframe = rawFrame.packetIsKeyframe
            }
            guard let ptsTicks = rawFrame.details?.pts
                ?? RationalTime.ticks(rawFrame.presentationTime, in: request.timebase)
                ?? roundedTicks(rawFrame.presentationTime, in: request.timebase) else {
                continue
            }
            guard ptsTicks >= request.windowStartPTS && ptsTicks <= request.windowEndPTS else { continue }
            let durationTicks = rawFrame.details?.duration
                ?? RationalTime.ticks(rawFrame.duration, in: request.timebase)
                ?? 0
            let pts = RationalTime(rawPTS: ptsTicks, startPTS: request.startTimePTS, timebase: request.timebase)
            let duration = durationTicks > 0 ? RationalTime(rawPTS: durationTicks, timebase: request.timebase) : nil
            let metadata = buildFrameMetadata(
                rawFrame,
                pts: pts,
                duration: duration,
                fieldOrder: sourceOrder,
                streamColor: request.streamColor,
                streamChroma: request.streamChroma
            )
            entries.append(GOPRingBuffer.Entry(
                decoded: finalFrame,
                pts: pts,
                duration: duration,
                metadata: metadata,
                fieldOrder: sourceOrder,
                byteSize: GOPRingBuffer.byteSize(of: finalFrame.pixelBuffer)
            ))
        }

        return Result(
            entries: entries,
            coversStartOfStream: packetBatch.coversStartOfStream,
            coversEndOfStream: packetBatch.coversEndOfStream
        )
    }

    private struct PacketBatch {
        let packets: [Packet]
        let alreadyPrepared: Bool
        let coversStartOfStream: Bool
        let coversEndOfStream: Bool
    }

    private static func collectPackets(
        request: Request,
        keyMedia: MediaTime,
        endMedia: MediaTime,
        interrupt: ReadInterrupt
    ) throws -> PacketBatch {
        let reorderTail: Int = switch request.format.codec {
        case .av1, .vp9: 4
        case .h264, .hevc, .other: 24
        }
        // Fast path: read directly from Demuxer's in-RAM PacketStore when covered (zero disk I/O).
        if let store = request.demuxer?.store {
            let storedKey = store.storedKeyframes.last { $0 <= keyMedia } ?? store.storedKeyframes.first
            if let storedKey, storedKey <= keyMedia, store.covers(keyframe: storedKey, through: endMedia),
               var cursor = store.videoCursor(atKeyframe: storedKey) {
                var packets: [Packet] = []
                var pastEnd = 0
                var reachedEnd = false
                while pastEnd <= reorderTail {
                    switch store.next(&cursor) {
                    case .packet(let packet):
                        packets.append(packet)
                        let pts = packet.rawPTS ?? packet.rawDTS ?? request.windowStartPTS
                        if pts > request.windowEndPTS { pastEnd += 1 }
                    case .endOfStream:
                        // Reorder lookahead can reach EOF beyond the last requested frame.
                        reachedEnd = pastEnd == 0
                        pastEnd = reorderTail + 1
                    case .needMore, .invalidated:
                        packets.removeAll()
                        pastEnd = reorderTail + 1
                    }
                }
                if !packets.isEmpty {
                    let coversStart = request.windowStartPTS <= request.startTimePTS
                    return PacketBatch(
                        packets: packets,
                        alreadyPrepared: true,
                        coversStartOfStream: coversStart,
                        coversEndOfStream: reachedEnd
                    )
                }
            }
        }

        // Fallback path: private zero-side-effect MediaSource seek + demux.
        let source = try request.source.openEngineReader(
            preferredVideoStream: request.videoStreamIndex,
            interrupt: interrupt,
            trackLog: false,
            dvdCSSLibraryPath: request.dvdCSSLibraryPath
        )
        for idx in 0..<source.streamCount where idx != request.videoStreamIndex {
            source.stream(idx)?.pointee.discard = AVDISCARD_ALL
        }
        var packets: [Packet] = []
        let coversStart = request.windowStartPTS <= request.startTimePTS
        if request.keyframePTS > request.startTimePTS {
            let landed = try source.seekVerified(toKeyframe: keyMedia)
            packets.append(contentsOf: landed.filter { $0.streamIndex == request.videoStreamIndex })
        }
        var pastEnd = 0
        var reachedEnd = false
        while pastEnd <= reorderTail {
            try Task.checkCancellation()
            guard let packet = try source.readPacket() else {
                reachedEnd = pastEnd == 0
                break
            }
            guard packet.streamIndex == request.videoStreamIndex else { continue }
            packets.append(packet)
            let pts = packet.rawPTS ?? packet.rawDTS ?? request.windowStartPTS
            if pts > request.windowEndPTS { pastEnd += 1 }
        }
        return PacketBatch(
            packets: packets,
            alreadyPrepared: false,
            coversStartOfStream: coversStart,
            coversEndOfStream: reachedEnd
        )
    }

    static func buildFrameMetadata(
        _ frame: DecodedFrame,
        pts: RationalTime,
        duration: RationalTime?,
        fieldOrder: FieldOrder,
        streamColor: ColorMetadata,
        streamChroma: AVChromaLocation
    ) -> FrameMetadata {
        let details = frame.details
        let color = details.map {
            ColorMetadata(
                $0.color,
                chroma: $0.chromaLocation == AVCHROMA_LOC_UNSPECIFIED ? streamChroma : $0.chromaLocation,
                depth: $0.bitDepth,
                dolbyVision: streamColor.dolbyVision
            )
        } ?? streamColor
        return FrameMetadata(
            pts: pts,
            duration: duration,
            generation: frame.generation,
            interlaced: details.map { $0.flags & AV_FRAME_FLAG_INTERLACED != 0 } ?? (fieldOrder != .progressive),
            topFieldFirst: details.map { $0.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0 } ?? (fieldOrder == .topFirst),
            fieldOrder: fieldOrder,
            repeatPict: details.map { Int($0.repeatPict) },
            pictureType: details.map { String(UnicodeScalar(UInt8(bitPattern: av_get_picture_type_char($0.pictureType)))) },
            isKeyframe: details.map { $0.flags & AV_FRAME_FLAG_KEY != 0 } ?? (frame.packetIsKeyframe == true),
            color: color
        )
    }

    static func roundedTicks(_ time: CMTime, in base: Rational) -> Int64? {
        guard time.isNumeric, time.timescale > 0, base.num > 0, base.den > 0 else { return nil }
        let numerator = Int128(time.value) * Int128(base.den)
        let denominator = Int128(time.timescale) * Int128(base.num)
        guard denominator > 0 else { return nil }
        let half = denominator / 2
        let rounded = numerator >= 0 ? (numerator + half) / denominator : (numerator - half) / denominator
        return Int64(clamping: rounded)
    }

    private final class FrameCollector: Sendable {
        private let frames = Mutex<[DecodedFrame]>([])

        func append(_ frame: DecodedFrame) {
            frames.withLock { $0.append(frame) }
        }

        func takeAll() -> [DecodedFrame] {
            frames.withLock { $0 }
        }
    }
}
