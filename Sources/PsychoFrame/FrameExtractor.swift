import CReelDeps
import CoreMedia
import Foundation
import ReelCore
import ReelEngine
import Synchronization

/// Resampling filters available in zscale.
public enum ZScaleKernel: String, Sendable, Hashable, Codable {
    /// Six-tap spline interpolation.
    case spline36
    /// Windowed sinc interpolation.
    case lanczos
    /// Cubic interpolation.
    case bicubic
    /// Linear interpolation.
    case bilinear
    /// Nearest sample.
    case point
}

/// Quantization treatment for reduced precision.
public enum ZScaleDither: String, Sendable, Hashable, Codable {
    /// Propagate quantization error to adjacent samples.
    case errorDiffusion = "error_diffusion"
    /// Apply a repeating threshold pattern.
    case ordered
    /// Add random noise before quantization.
    case random
    /// Quantize directly.
    case none
}

/// Spatial processing applied after temporal reconstruction.
public struct ZScaleOutputOptions: Sendable, Hashable {
    /// Output dimensions in pixels, or the decoded dimensions.
    public let size: VideoSize?
    /// Resampling filter.
    public let kernel: ZScaleKernel
    /// Quantization treatment.
    public let dither: ZScaleDither
    /// Canonical FFmpeg pixel format name, or the input format when omitted.
    public let pixelFormat: String?

    /// Creates a zscale operation with optional resizing and format conversion.
    public init(size: VideoSize? = nil, kernel: ZScaleKernel = .spline36, dither: ZScaleDither = .none,
                pixelFormat: String? = nil) {
        self.size = size
        self.kernel = kernel
        self.dither = dither
        self.pixelFormat = pixelFormat
    }
}

/// An address on the transformed presentation timeline.
public enum FrameExtractionTarget: Sendable, Hashable {
    /// Zero-based output picture number.
    case frameIndex(Int)
    /// First output picture starting at or after the normalized time.
    case pts(RationalTime)
}

/// An immutable request. Multiple requests may address the same picture.
public struct FrameExtractionRequest: Sendable {
    /// Caller-supplied correlation token echoed in both result and identity.
    public let requestID: UUID
    /// Address on the output timeline.
    public let target: FrameExtractionTarget
    /// Replaces session color corrections for this request.
    public let colorOverride: ColorOverride?
    /// Optional zscale conversion.
    public let output: ZScaleOutputOptions?

    /// Creates a request with a fresh identifier unless one is supplied.
    public init(requestID: UUID = UUID(), target: FrameExtractionTarget, colorOverride: ColorOverride? = nil,
                output: ZScaleOutputOptions? = nil) {
        self.requestID = requestID
        self.target = target
        self.colorOverride = colorOverride
        self.output = output
    }
}

/// Shared settings for independent off-clock decode cursors.
public struct FrameExtractorConfiguration: Sendable {
    /// File, selected DVD title, or Blu-ray playlist.
    public let source: MediaSource
    /// Temporal processing performed before selecting output pictures.
    public let transform: SourceTransform
    /// AV1 grain synthesis preference. Other codecs ignore it.
    public let av1FilmGrainPolicy: AV1FilmGrainPolicy
    /// Optional presentation index for the same source and stream.
    public let packetIndex: VideoPacketIndex?
    /// Optional admission control for each in-flight pull or scan.
    public let resourceBudget: ResourceBudgetCoordinator?
    /// Corrections used when a request omits its override.
    public let defaultColorOverride: ColorOverride

    /// Configures extraction without opening media or scheduling work.
    public init(source: MediaSource, transform: SourceTransform = .none, av1FilmGrainPolicy: AV1FilmGrainPolicy = .default,
                packetIndex: VideoPacketIndex? = nil, resourceBudget: ResourceBudgetCoordinator? = nil,
                defaultColorOverride: ColorOverride = .init()) {
        self.source = source
        self.transform = transform
        self.av1FilmGrainPolicy = av1FilmGrainPolicy
        self.packetIndex = packetIndex
        self.resourceBudget = resourceBudget
        self.defaultColorOverride = defaultColorOverride
    }
}

/// A correlated, independently owned result.
public struct ExtractedFrameResult: Sendable {
    /// The request's original identifier.
    public let requestID: UUID
    /// Owned pixels and source metadata.
    public let frame: SoftwareVideoFrame
    /// Decoder, transform and output precision evidence.
    public let provenance: ProcessingProvenance
}

/// Cumulative work performed by an extractor, excluding demux-only indexing.
public struct FrameExtractionStatistics: Sendable {
    /// Number of explicit keyframe seeks.
    public internal(set) var seeks = 0
    /// Pictures received from the decoder, including preroll.
    public internal(set) var decodedFrames = 0
    /// Number of demux-only indexes built by this session.
    public internal(set) var indexBuilds = 0
}

/// Reusable, playback-independent extraction. Each stream owns its decoder and filter state.
public final class FrameExtractor: Sendable {
    let configuration: FrameExtractorConfiguration
    let sourceID = UUID()
    private let cache = IndexCache()
    private let paused = Mutex(false)
    fileprivate let counters = Mutex(FrameExtractionStatistics())

    /// Creates a lazy session.
    public init(configuration: FrameExtractorConfiguration) { self.configuration = configuration }

    /// A consistent snapshot of session work.
    public var statistics: FrameExtractionStatistics { counters.withLock { $0 } }

    /// Suspend all cursors at their next cooperative checkpoint.
    public func pause() { paused.withLock { $0 = true } }

    /// Allow suspended cursors to continue.
    public func resume() { paused.withLock { $0 = false } }

    func checkpoint() async throws {
        try Task.checkCancellation()
        while paused.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
    }

    fileprivate func index() async throws -> VideoPacketIndex {
        if let index = configuration.packetIndex { return index }
        return try await cache.get(self)
    }

    /// Returns results in presentation order. Use the echoed IDs to recover caller order.
    public func extractBatch(_ requests: [FrameExtractionRequest]) async throws -> [ExtractedFrameResult] {
        var results = [ExtractedFrameResult]()
        for try await result in streamBatch(requests) { results.append(result) }
        return results
    }

    /// Pulls one result at a time in presentation order. Dropping the stream releases its cursor.
    public func streamBatch(_ requests: [FrameExtractionRequest]) -> AsyncThrowingStream<ExtractedFrameResult, Error> {
        let cursor = ExtractionCursor(self, requests: requests)
        return AsyncThrowingStream(unfolding: { try await cursor.pull() })
    }

    func admitted<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await checkpoint()
        guard let budget = configuration.resourceBudget else { return try await work() }
        guard let token = await budget.reserve(.request) else { throw FrameExtractionError.budgetExceeded }
        do {
            let value = try await work()
            await budget.release(token)
            return value
        } catch {
            await budget.release(token)
            throw error
        }
    }

    private actor IndexCache {
        var cached: VideoPacketIndex?
        var building = false

        func get(_ session: FrameExtractor) async throws -> VideoPacketIndex {
            while building { try await Task.sleep(for: .milliseconds(10)) }
            if let cached { return cached }
            building = true
            defer { building = false }
            let index = try await VideoPacketIndexer.index(session.configuration.source)
            cached = index
            session.counters.withLock { $0.indexBuilds += 1 }
            return index
        }
    }
}

private struct BatchPlan {
    var indexed: ArraySlice<(Int, FrameExtractionRequest)> = []
    var timed: ArraySlice<(RationalTime, FrameExtractionRequest)> = []
    var empty: Bool { indexed.isEmpty && timed.isEmpty }

    init(_ requests: [FrameExtractionRequest], transform: SourceTransform, index: VideoPacketIndex?) throws {
        for request in requests {
            switch request.target {
            case .frameIndex(let number):
                guard number >= 0, index.map({ number < $0.count }) ?? true else { throw FrameExtractionError.outOfRange }
                indexed.append((number, request))
            case .pts(let time):
                guard time.timebase.num > 0, time.timebase.den > 0, time.normalizedPTS >= 0 else {
                    throw TimelineError.invalidArgument
                }
                guard let index else {
                    timed.append((time, request))
                    continue
                }
                var low = 0
                var high = index.count
                while low < high {
                    let mid = (low + high) / 2
                    let pts: RationalTime
                    if case .assumeFPS(let rate) = transform {
                        guard rate.denominator > 0, rate.numerator > 0 else { throw TimelineError.invalidArgument }
                        pts = RationalTime(rawPTS: Int64(mid), timebase: Rational(rate.denominator, rate.numerator))
                    } else { pts = index.rationalTime(for: index.entries[mid]) }
                    if precedes(pts, time) { low = mid + 1 } else { high = mid }
                }
                guard low < index.count else { throw FrameExtractionError.outOfRange }
                indexed.append((low, request))
            }
        }
        indexed.sort { $0.0 < $1.0 }
        timed.sort { $0.0 < $1.0 }
    }

    mutating func pop(for picture: OutputPicture) throws -> FrameExtractionRequest? {
        if let (number, request) = indexed.first {
            guard number >= picture.ordinal else { throw FrameExtractionError.outOfRange }
            if number == picture.ordinal {
                indexed.removeFirst()
                return request
            }
        }
        if let (pts, request) = timed.first, !precedes(picture.pts, pts) {
            timed.removeFirst()
            return request
        }
        return nil
    }
}

private func precedes(_ a: RationalTime, _ b: RationalTime) -> Bool {
    Int128(a.normalizedPTS) * Int128(a.timebase.num) * Int128(b.timebase.den)
        < Int128(b.normalizedPTS) * Int128(b.timebase.num) * Int128(a.timebase.den)
}

actor ExtractionCursor {
    let session: FrameExtractor
    nonisolated let interrupt = ReadInterrupt()
    private var requests: [FrameExtractionRequest]
    private var plan: BatchPlan?
    private var current: OutputPicture?
    private var decoder: DecodeSession?
    private let scaler = PictureScaler()

    init(_ session: FrameExtractor, requests: [FrameExtractionRequest] = []) {
        self.session = session
        self.requests = requests
    }

    nonisolated func pull() async throws -> ExtractedFrameResult? {
        guard await hasWork else { return nil }
        do {
            return try await session.admitted {
                try await withTaskCancellationHandler {
                    try await self.extract()
                } onCancel: { self.interrupt.abort() }
            }
        } catch {
            await close()
            try Task.checkCancellation()
            throw error
        }
    }

    private var hasWork: Bool { !(plan?.empty ?? requests.isEmpty) }

    private func close() {
        current = nil
        decoder = nil
        plan = nil
        requests = []
    }

    private func extract() async throws -> ExtractedFrameResult? {
        if plan == nil {
            let transform = session.configuration.transform
            let index = transform.temporal ? nil : try await session.index()
            plan = try BatchPlan(requests, transform: transform, index: index)
            requests = []
            decoder = try DecodeSession(session, interrupt: interrupt, index: index)
        }
        while hasWork {
            try await session.checkpoint()
            if let current, let request = try plan?.pop(for: current) {
                let result = try current.result(request, configuration: session.configuration, scaler: scaler)
                if !hasWork { close() }
                try Task.checkCancellation()
                return result
            }
            try decoder?.seekIfNeeded(target: plan?.indexed.first?.0)
            current = try await nextPicture()
            if current == nil { throw FrameExtractionError.outOfRange }
        }
        return nil
    }

    func nextPicture() async throws -> OutputPicture? {
        if decoder == nil { decoder = try DecodeSession(session, interrupt: interrupt, index: nil) }
        guard let decoder else { throw EngineError.noPlayableStream }
        while true {
            try await session.checkpoint()
            if let output = try decoder.advance() { return output }
            if decoder.finished { return nil }
        }
    }
}

/// Synchronous native operations are confined to one ExtractionCursor actor.
private final class DecodeSession {
    let session: FrameExtractor
    let reader: OfflineVideoReader
    let index: VideoPacketIndex?
    let timeline: PlayItemTimeline?
    let instance = UUID()
    let sequence: TemporalSequence?
    private var packet: UnsafeMutablePointer<AVPacket>?
    private var nextOrdinal = 0
    private var draining = false
    private var flushed = false
    private var sought = false
    private var lastSeek = -1
    private(set) var finished = false

    init(_ session: FrameExtractor, interrupt: ReadInterrupt, index: VideoPacketIndex?) throws {
        self.session = session
        self.index = index
        let config = session.configuration
        let target = try config.source.resolveOpenTarget()
        timeline = target.inputFormat?.playItems
        let input = try ReelEngine.MediaSource(url: target.url, interrupt: interrupt, trackLog: false, inputFormat: target.inputFormat)
        reader = try OfflineVideoReader(input, keyframesOnly: false, grain: config.av1FilmGrainPolicy)
        packet = av_packet_alloc()
        let rate = av_guess_frame_rate(input.formatContext, reader.stream, nil)
        sequence = config.transform.temporal
            ? TemporalSequence(transform: config.transform, base: reader.base, rate: Rational(rate.num, rate.den)) : nil
    }

    deinit { av_packet_free(&packet) }

    func seekIfNeeded(target: Int?) throws {
        guard let target, let index, let entry = index.entry(atFrameIndex: target),
              let key = index.nearestKeyframe(toPTS: entry.pts), key.frameIndex > nextOrdinal,
              key.timestampProvenance == .pts, !sought, key.frameIndex > lastSeek,
              let time = MediaTime(index.rationalTime(for: key).rawCMTime) else { return }
        try reader.reader.seek(toKeyframe: time)
        avcodec_flush_buffers(reader.context)
        session.counters.withLock { $0.seeks += 1 }
        nextOrdinal = key.frameIndex
        lastSeek = key.frameIndex
        sought = true
        draining = false
    }

    func advance() throws -> OutputPicture? {
        if let result = try sequence?.next() { return result }
        if flushed {
            finished = true
            return nil
        }
        let picture = try Picture()
        let status = avcodec_receive_frame(reader.context, picture.frame)
        if status == reel_averror_eagain() {
            try feed()
            return nil
        }
        if status == reel_averror_eof() {
            flushed = true
            try sequence?.finish()
            return nil
        }
        try FFmpegError.check(status, "receive extraction frame")
        session.counters.withLock { $0.decodedFrames += 1 }
        let raw = picture.frame.pointee.best_effort_timestamp
        if sought, raw != reel_av_nopts(), let landing = index?.nearestFrame(toPTS: raw) {
            nextOrdinal = landing.frameIndex
        }
        sought = false
        let ordinal = nextOrdinal
        nextOrdinal += 1
        let info = metadata(picture, raw: raw, ordinal: ordinal)
        let start = info.identity.normalizedTimelinePTS
        let duration = info.identity.originalDuration?.rawPTS ?? 1
        if let sequence {
            try sequence.push(picture, info: info, index: ordinal, duration: duration)
            return nil
        }
        let end = RationalTime(rawPTS: start.normalizedPTS + duration, timebase: reader.base)
        return OutputPicture(picture: picture, info: info, ordinal: ordinal, pts: start, end: end, contributors: [])
    }

    private func feed() throws {
        guard let packet, !draining else { throw EngineError.decoderFailed("Missing extraction packet") }
        defer { av_packet_unref(packet) }
        let status = try reader.reader.readFrame(into: packet)
        draining = status == reel_averror_eof()
        if !draining {
            try FFmpegError.check(status, "read extraction packet")
            guard packet.pointee.stream_index == reader.stream.pointee.index else { return }
        }
        try FFmpegError.check(avcodec_send_packet(reader.context, draining ? nil : packet), "send extraction packet")
    }

    private func metadata(_ picture: Picture, raw: Int64, ordinal: Int) -> DecodedInfo {
        let entry = index?.entry(atFrameIndex: ordinal)
        let frame = picture.frame.pointee
        let origin = index?.startTimePTS ?? reader.origin
        let pts = raw == reel_av_nopts() ? entry?.pts ?? origin : raw
        let time = RationalTime(rawPTS: pts, startPTS: origin, timebase: reader.base)
        let ticks = av_rescale_q(time.normalizedPTS, reader.stream.pointee.time_base, .init(num: 1, den: 90_000))
        let duration = frame.duration > 0 ? frame.duration : entry?.duration ?? 0
        let provenance = entry?.timestampProvenance ?? (frame.pts == reel_av_nopts() ? .interpolated : .pts)
        let dts = entry?.dts ?? frame.pkt_dts
        let id = FrameIdentity(
            sourceID: session.sourceID, streamIndex: Int(reader.stream.pointee.index),
            bdmvSegmentOccurrence: timeline?.segmentIndex(at: ticks),
            originalPTS: provenance == .pts ? RationalTime(rawPTS: pts, timebase: reader.base) : nil,
            originalDTS: dts == reel_av_nopts() ? nil : RationalTime(rawPTS: dts, timebase: reader.base),
            originalDuration: duration > 0 ? RationalTime(rawPTS: duration, timebase: reader.base) : nil,
            normalizedTimelinePTS: time, presentationIndex: ordinal, decoderInstanceID: instance, decodePath: .offClockSoftware,
            timestampProvenance: provenance, timingConfidence: provenance == .pts ? .exact : .estimated)
        return DecodedInfo(picture, reader: reader, identity: id, configuration: session.configuration)
    }
}
