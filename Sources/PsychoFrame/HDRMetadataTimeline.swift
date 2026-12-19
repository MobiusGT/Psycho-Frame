import Foundation
import ReelCore
import ReelEngine

/// Signal families observed in sampled pictures. Dynamic formats can coexist with a PQ base.
public enum HDRFormatKind: String, Sendable, Hashable, Codable {
    /// Standard dynamic range or untagged pictures.
    case sdr
    /// PQ base signal.
    case hdr10
    /// SMPTE ST 2094-40 dynamic metadata.
    case hdr10Plus
    /// Hybrid log-gamma signal.
    case hlg
    /// Dolby Vision configuration or RPU evidence.
    case dolbyVision
}

/// Selects pictures and retention for a playback-independent metadata pass.
public struct HDRMetadataTimelineRequest: Sendable, Hashable, Codable {
    /// Media selection to decode.
    public let source: MediaSource
    /// Inclusive normalized presentation interval, or the full source.
    public let timeRange: ClosedRange<RationalTime>?
    /// Sample every Nth picture starting with the first in range. Must be positive.
    public let frameStride: Int
    /// Smallest change in any PQ component from the last retained point.
    public let l1ChangeThreshold: UInt16
    /// Keep every sampled Level 1 value in addition to change points.
    public let retainL1Samples: Bool

    /// Defaults to every picture and compact luminance tracking.
    public init(source: MediaSource, timeRange: ClosedRange<RationalTime>? = nil, frameStride: Int = 1,
                l1ChangeThreshold: UInt16 = 1, retainL1Samples: Bool = false) {
        self.source = source
        self.timeRange = timeRange
        self.frameStride = frameStride
        self.l1ChangeThreshold = l1ChangeThreshold
        self.retainL1Samples = retainL1Samples
    }
}

/// Inclusive first and last observations of an unbroken run of sampled pictures.
public struct HDRFrameSpan: Sendable, Hashable, Codable {
    /// Zero-based source ordinal of the first picture.
    public let firstFrame: Int
    /// Zero-based source ordinal of the last picture.
    public internal(set) var lastFrame: Int
    /// Time of the first sampled picture.
    public let firstPTS: RationalTime
    /// Time of the last sampled picture.
    public internal(set) var lastPTS: RationalTime

    mutating func extend(_ update: HDRMetadataTimelineUpdate) {
        lastFrame = update.frameIndex
        lastPTS = update.pts
    }
}

/// Metadata compared for the main timeline. Level 1 and Level 5 have independent timelines.
public struct HDRMetadataState: Sendable, Hashable, Codable {
    /// Effective color tags including static metadata and decoder configuration.
    public let color: ColorMetadata
    /// RPU profile, bit depth and configuration evidence.
    public let dolbyVisionHeader: DolbyVisionRPUHeader?
    /// Scene parameters for every HDR10+ window.
    public let hdr10Plus: HDR10PlusMetadata?
    /// Mastering display expressed in chromaticities and cd/m².
    public var masteringDisplay: MasteringDisplayVolume? {
        color.masteringDisplay.map { display in
            .init(red: .init(x: display.red.x, y: display.red.y), green: .init(x: display.green.x, y: display.green.y),
                  blue: .init(x: display.blue.x, y: display.blue.y), whitePoint: .init(x: display.whitePoint.x, y: display.whitePoint.y),
                  maxLuminance: display.maxLuminance, minLuminance: display.minLuminance)
        }
    }
    /// Maximum content and frame-average light levels in cd/m².
    public var contentLightLevel: ContentLightLevelInfo? {
        color.contentLightLevel.map { .init(maxCLL: Double($0.maxCLL), maxFALL: Double($0.maxFALL)) }
    }

    /// Base and enhancement formats signaled on this picture.
    public var formats: Set<HDRFormatKind> {
        var result = Set<HDRFormatKind>()
        if color.isPQ { result.insert(.hdr10) }
        if color.isHLG { result.insert(.hlg) }
        if color.dolbyVision != nil || dolbyVisionHeader != nil { result.insert(.dolbyVision) }
        if hdr10Plus != nil { result.insert(.hdr10Plus) }
        return result.isEmpty ? [.sdr] : result
    }
}

/// First picture whose static tags or dynamic configuration differ from the previous sample.
public struct HDRMetadataChangeEvent: Sendable, Hashable, Codable {
    /// Source ordinal where the new state begins.
    public let frameIndex: Int
    /// Normalized presentation time.
    public let pts: RationalTime
    /// Last observed state.
    public let previous: HDRMetadataState
    /// Replacement state.
    public let current: HDRMetadataState
}

/// Run with unchanged effective tags, Dolby Vision header and HDR10+ parameters.
public struct HDRMetadataTimelineSpan: Sendable, Hashable, Codable {
    /// Inclusive sample endpoints.
    public internal(set) var range: HDRFrameSpan
    /// Metadata shared by this run.
    public let state: HDRMetadataState
}

/// Run with a constant Dolby Vision Level 5 active area.
public struct DolbyVisionActiveAreaSpan: Sendable, Hashable, Codable {
    /// Inclusive sample endpoints.
    public internal(set) var range: HDRFrameSpan
    /// Left, right, top and bottom crop in pixels.
    public let offsets: DolbyVisionLevel5Metadata
}

/// HDR10+ scene with constant window statistics and tone mapping.
public struct HDR10PlusTimelineSpan: Sendable, Hashable, Codable {
    /// Inclusive sample endpoints.
    public internal(set) var range: HDRFrameSpan
    /// Window maxSCL, average MaxRGB, knee points and curve anchors.
    public let metadata: HDR10PlusMetadata
    /// Whether any window signals a tone mapping curve.
    public var hasToneMappingCurve: Bool { metadata.windows.contains { !$0.knee.isEmpty } }
}

/// Dolby Vision Level 1 PQ codes at one presentation time.
public struct DolbyVisionL1Sample: Sendable, Hashable, Codable {
    /// Source presentation ordinal.
    public let frameIndex: Int
    /// Normalized presentation time.
    public let pts: RationalTime
    /// Minimum code value.
    public let minPQ: UInt16
    /// Maximum code value.
    public let maxPQ: UInt16
    /// Average code value.
    public let avgPQ: UInt16
}

/// Extrema over all observed Level 1 values, before thresholding.
public struct DolbyVisionL1Summary: Sendable, Hashable, Codable {
    /// Number of sampled pictures with Level 1 metadata.
    public internal(set) var count: Int
    /// Range of minimum codes.
    public internal(set) var minPQ: ClosedRange<UInt16>
    /// Range of maximum codes.
    public internal(set) var maxPQ: ClosedRange<UInt16>
    /// Range of average codes.
    public internal(set) var avgPQ: ClosedRange<UInt16>
    /// First value of each continuous signal and subsequent threshold crossings.
    public internal(set) var changePoints: [DolbyVisionL1Sample]

    init(_ value: DolbyVisionL1Sample) {
        count = 1
        minPQ = value.minPQ...value.minPQ
        maxPQ = value.maxPQ...value.maxPQ
        avgPQ = value.avgPQ...value.avgPQ
        changePoints = [value]
    }

    mutating func add(_ value: DolbyVisionL1Sample, threshold: UInt16, resumed: Bool) {
        count += 1
        minPQ = min(minPQ.lowerBound, value.minPQ)...max(minPQ.upperBound, value.minPQ)
        maxPQ = min(maxPQ.lowerBound, value.maxPQ)...max(maxPQ.upperBound, value.maxPQ)
        avgPQ = min(avgPQ.lowerBound, value.avgPQ)...max(avgPQ.upperBound, value.avgPQ)
        guard let last = changePoints.last else { return }
        let delta = max(abs(Int(value.minPQ) - Int(last.minPQ)), abs(Int(value.maxPQ) - Int(last.maxPQ)),
                        abs(Int(value.avgPQ) - Int(last.avgPQ)))
        if resumed || delta >= max(1, Int(threshold)) { changePoints.append(value) }
    }
}

/// One owned metadata observation. No pixel planes or decoder pointers escape the pull.
public struct HDRMetadataTimelineUpdate: Sendable, Hashable, Codable {
    /// Zero-based presentation ordinal in the untrimmed source selection.
    public let frameIndex: Int
    /// Time relative to the selected stream origin.
    public let pts: RationalTime
    /// Container, bitstream, picture and effective color evidence.
    public let color: ColorMetadataProvenance
    /// Comparable static and dynamic scene metadata.
    public let state: HDRMetadataState
    /// Luminance codes when present.
    public let level1: DolbyVisionL1Sample?
    /// Active area offsets when present.
    public let level5: DolbyVisionLevel5Metadata?

    var range: HDRFrameSpan { .init(firstFrame: frameIndex, lastFrame: frameIndex, firstPTS: pts, lastPTS: pts) }
}

/// Timeline in presentation order. Strided scans describe sampled pictures only.
public struct HDRMetadataTimelineReport: Sendable, Hashable, Codable {
    /// Inspected selection.
    public let source: MediaSource
    /// Number of pictures sampled in range.
    public let frameCount: Int
    /// All observed signal families.
    public let formats: Set<HDRFormatKind>
    /// Contiguous runs of identical metadata.
    public let spans: [HDRMetadataTimelineSpan]
    /// Transitions between consecutive runs.
    public let changes: [HDRMetadataChangeEvent]
    /// Level 5 runs, split at gaps in metadata.
    public let activeAreaSpans: [DolbyVisionActiveAreaSpan]
    /// Luminance extrema and change points when present.
    public let l1Summary: DolbyVisionL1Summary?
    /// Full sampled curve, or nil for compact retention.
    public let l1Samples: [DolbyVisionL1Sample]?
    /// Dynamic scene runs, split at gaps in metadata.
    public let hdr10PlusSpans: [HDR10PlusTimelineSpan]
    /// Processing environment and first sampled picture evidence.
    public let provenance: ProcessingProvenance
}

struct HDRTimelineAccumulator {
    let request: HDRMetadataTimelineRequest
    private var count = 0
    private var formats = Set<HDRFormatKind>()
    private var spans = [HDRMetadataTimelineSpan]()
    private var changes = [HDRMetadataChangeEvent]()
    private var areas = [DolbyVisionActiveAreaSpan]()
    private var scenes = [HDR10PlusTimelineSpan]()
    private var summary: DolbyVisionL1Summary?
    private var samples = [DolbyVisionL1Sample]()
    private var previous: HDRMetadataTimelineUpdate?

    init(_ request: HDRMetadataTimelineRequest) { self.request = request }

    mutating func observe(_ update: HDRMetadataTimelineUpdate) {
        count += 1
        formats.formUnion(update.state.formats)
        if update.level1 != nil || update.level5 != nil { formats.insert(.dolbyVision) }
        if let previous, previous.state == update.state {
            spans[spans.count - 1].range.extend(update)
        } else {
            if let previous {
                changes.append(.init(frameIndex: update.frameIndex, pts: update.pts, previous: previous.state, current: update.state))
            }
            spans.append(.init(range: update.range, state: update.state))
        }
        if let area = update.level5 {
            if previous?.level5 == area {
                areas[areas.count - 1].range.extend(update)
            } else { areas.append(.init(range: update.range, offsets: area)) }
        }
        if let scene = update.state.hdr10Plus {
            if previous?.state.hdr10Plus == scene {
                scenes[scenes.count - 1].range.extend(update)
            } else { scenes.append(.init(range: update.range, metadata: scene)) }
        }
        if let value = update.level1 {
            if request.retainL1Samples { samples.append(value) }
            if summary == nil {
                summary = .init(value)
            } else {
                let resumed = previous?.level1 == nil
                let threshold = request.l1ChangeThreshold
                summary?.add(value, threshold: threshold, resumed: resumed)
            }
        }
        previous = update
    }

    func report(provenance: ProcessingProvenance? = nil) -> HDRMetadataTimelineReport {
        .init(source: request.source, frameCount: count, formats: formats, spans: spans, changes: changes,
              activeAreaSpans: areas, l1Summary: summary, l1Samples: request.retainL1Samples ? samples : nil,
              hdr10PlusSpans: scenes, provenance: provenance ?? analysisProvenance(request.source, operation: "HDR metadata"))
    }
}

private struct TimelinePicture: Sendable {
    let update: HDRMetadataTimelineUpdate
    let identity: FrameIdentity
    let decode: ProcessingDecode
}

private extension ExtractionCursor {
    func metadataPicture() async throws -> TimelinePicture? {
        guard let picture = try await nextPicture() else { return nil }
        return try autoreleasepool {
            try Task.checkCancellation()
            let info = picture.info
            let color = info.color(.init())
            let level = info.dovi?.level1.map {
                DolbyVisionL1Sample(frameIndex: picture.ordinal, pts: picture.pts,
                                    minPQ: $0.minPq, maxPQ: $0.maxPq, avgPQ: $0.avgPq)
            }
            let state = HDRMetadataState(color: color.effective, dolbyVisionHeader: info.dovi?.header, hdr10Plus: info.hdr)
            let update = HDRMetadataTimelineUpdate(frameIndex: picture.ordinal, pts: picture.pts, color: color,
                                                   state: state, level1: level, level5: info.dovi?.level5)
            return TimelinePicture(update: update, identity: info.identity, decode: info.decode)
        }
    }
}

private actor HDRTimelineCursor {
    let request: HDRMetadataTimelineRequest
    private var cursor: ExtractionCursor?
    private var inRange = 0
    private var provenance: ProcessingProvenance?

    init(_ request: HDRMetadataTimelineRequest) {
        self.request = request
        cursor = ExtractionCursor(FrameExtractor(configuration: .init(source: request.source)))
    }

    // RationalTime's structural tie break must not exclude equivalent endpoints in another time base.
    private func earlier(_ lhs: RationalTime, _ rhs: RationalTime) -> Bool {
        Int128(lhs.normalizedPTS) * Int128(lhs.timebase.num) * Int128(rhs.timebase.den)
            < Int128(rhs.normalizedPTS) * Int128(rhs.timebase.num) * Int128(lhs.timebase.den)
    }

    func pull() async throws -> HDRMetadataTimelineUpdate? {
        guard let cursor else { return nil }
        guard request.frameStride > 0 else { throw TimelineError.invalidArgument }
        if let range = request.timeRange {
            for time in [range.lowerBound, range.upperBound] where time.timebase.den <= 0 || time.timebase.num <= 0 {
                throw TimelineError.invalidArgument
            }
        }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                while let picture = try await cursor.metadataPicture() {
                    let update = picture.update
                    if let range = request.timeRange {
                        if earlier(update.pts, range.lowerBound) { continue }
                        if earlier(range.upperBound, update.pts) { break }
                    }
                    defer { inRange += 1 }
                    guard inRange.isMultiple(of: request.frameStride) else { continue }
                    if provenance == nil {
                        provenance = analysisProvenance(request.source, operation: "HDR metadata",
                                                        stream: picture.identity.streamIndex, identity: picture.identity,
                                                        decode: picture.decode, color: update.color)
                    }
                    return update
                }
                self.cursor = nil
                return nil
            } onCancel: { cursor.interrupt.abort() }
        } catch {
            self.cursor = nil
            try Task.checkCancellation()
            throw error
        }
    }

    func report() async throws -> HDRMetadataTimelineReport {
        var accumulator = HDRTimelineAccumulator(request)
        while let update = try await pull() { accumulator.observe(update) }
        try Task.checkCancellation()
        return accumulator.report(provenance: provenance)
    }
}

extension PsychoFrameTools {
    /// Lazily decodes through the next requested picture, yielding only owned metadata.
    public static func streamHDRMetadataTimeline(
        _ request: HDRMetadataTimelineRequest
    ) -> AsyncThrowingStream<HDRMetadataTimelineUpdate, Error> {
        let cursor = HDRTimelineCursor(request)
        return AsyncThrowingStream(unfolding: { try await cursor.pull() })
    }

    /// Aggregates sampled metadata in one pass. Storage scales with changes and the optional full curve.
    public static func scanHDRMetadataTimeline(_ request: HDRMetadataTimelineRequest) async throws -> HDRMetadataTimelineReport {
        try await HDRTimelineCursor(request).report()
    }
}
