import CoreGraphics
import CoreText
import CReelDeps
import CryptoKit
import Foundation
import ReelCore

/// A disabled host capability prevented inspection before opening inputs.
public enum ASSInspectionError: Error, Equatable {
    /// The host must explicitly enable the associated capability.
    case capabilityDisabled(PsychoFrameCapability)
}

/// A UTF-8 script. Local files are opened only on the first pull.
public enum ASSScriptSource: Sendable {
    /// In-memory ASS text.
    case string(String)
    /// Encoded ASS bytes.
    case data(Data)
    /// A local ASS file.
    case file(URL)

    func bytes() throws -> Data {
        switch self {
        case .string(let text): return Data(text.utf8)
        case .data(let data): return data
        case .file(let url):
            guard url.isFileURL else { throw TimelineError.invalidArgument }
            return try Data(contentsOf: url)
        }
    }
}

/// Fonts private to one side of one inspection.
public enum ASSFontSource: Sendable {
    /// Font attachment copied into libass.
    case data(name: String, data: Data)
    /// Local directory of font files.
    case directory(URL)
}

/// Instants to render on the normalized subtitle timeline.
public enum ASSSampleTimes: Sendable {
    /// Explicit rational instants, in caller order.
    case timestamps([RationalTime])
    /// Explicit seconds, in caller order.
    case seconds([Double])
    /// Sorted unique dialogue midpoints.
    case midpoints
    /// Sorted unique starts, midpoints and exclusive ends.
    case transitionsAndMidpoints
    /// Sorted unique event start and end boundaries plus inter-event and trailing clear-screen epochs.
    case distinctEventSpans
    /// Contiguous deduplicated frames stepped on the exact integer video frame grid inside active event intervals.
    case distinctRenderedSpans(frameRate: RationalTime)

    func resolve(_ sessions: [ASSRenderSession]) throws -> [RationalTime] {
        switch self {
        case .timestamps(let times):
            for time in times { _ = try assMilliseconds(time) }
            return times
        case .seconds(let seconds):
            return try seconds.map {
                guard $0 >= 0, let ticks = Int64(exactly: ($0 * 1_000_000).rounded()) else {
                    throw TimelineError.invalidArgument
                }
                return RationalTime(rawPTS: ticks, timebase: .init(1, 1_000_000))
            }
        case .midpoints, .transitionsAndMidpoints:
            var times = Set<Int64>()
            for session in sessions {
                for event in session.events where event.Duration > 0 {
                    try Task.checkCancellation()
                    let start = event.Start
                    guard start >= 0, start <= Int64.max - event.Duration else { throw TimelineError.invalidArgument }
                    times.insert(start + event.Duration / 2)
                    if case .transitionsAndMidpoints = self {
                        times.insert(start)
                        times.insert(start + event.Duration)
                    }
                }
            }
            return times.sorted().map { RationalTime(rawPTS: $0, timebase: .init(1, 1_000)) }
        case .distinctEventSpans:
            return try ASSSampleTimes.eventBoundaries(sessions)
        case .distinctRenderedSpans(let frameRate):
            return try ASSSampleTimes.renderedSpanStartTimes(sessions, frameRate: frameRate)
        }
    }

    static func eventBoundaries(_ sessions: [ASSRenderSession]) throws -> [RationalTime] {
        var boundaries = Set<Int64>()
        for session in sessions {
            for event in session.events where event.Duration > 0 {
                try Task.checkCancellation()
                let start = event.Start
                guard start >= 0, start <= Int64.max - event.Duration else { throw TimelineError.invalidArgument }
                boundaries.insert(start)
                boundaries.insert(start + event.Duration)
            }
        }
        return boundaries.sorted().map { RationalTime(rawPTS: $0, timebase: .init(1, 1_000)) }
    }

    static func validateFrameRate(_ frameRate: RationalTime) throws -> (fpsNum: Int32, fpsDen: Int64) {
        guard frameRate.value > 0, frameRate.timescale > 0,
              let fpsNum = Int32(exactly: frameRate.value) else {
            throw TimelineError.invalidArgument
        }
        return (fpsNum, Int64(frameRate.timescale))
    }

    static func activeFrameRanges(
        _ sessions: [ASSRenderSession],
        fpsNum: Int32,
        fpsDen: Int64
    ) throws -> [Range<Int64>] {
        var intervals = [(start: Int64, end: Int64)]()
        for session in sessions {
            for event in session.events where event.Duration > 0 {
                try Task.checkCancellation()
                let start = event.Start
                guard start >= 0, start <= Int64.max - event.Duration else { throw TimelineError.invalidArgument }
                intervals.append((start, start + event.Duration))
            }
        }
        guard !intervals.isEmpty else { return [] }
        intervals.sort { ($0.start, $0.end) < ($1.start, $1.end) }

        var merged = [(start: Int64, end: Int64)]()
        for interval in intervals {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1].end = max(last.end, interval.end)
            } else {
                merged.append(interval)
            }
        }

        let denom = Int128(fpsDen) * 1_000
        func firstFrame(atOrAfter ms: Int64) throws -> Int64 {
            let num = Int128(ms) * Int128(fpsNum)
            let frame = (num + denom - 1) / denom
            guard let exact = Int64(exactly: frame) else { throw TimelineError.invalidArgument }
            return exact
        }

        var ranges = [Range<Int64>]()
        for interval in merged {
            try Task.checkCancellation()
            let lower = try firstFrame(atOrAfter: interval.start)
            let upper = try firstFrame(atOrAfter: interval.end)
            guard lower < upper else { continue }
            if let last = ranges.last, lower <= last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, upper)
            } else {
                ranges.append(lower..<upper)
            }
        }
        return ranges
    }

    static func frameGridTime(_ frameIndex: Int64, fpsNum: Int32, fpsDen: Int64) throws -> RationalTime {
        let ticks = Int128(frameIndex) * Int128(fpsDen)
        guard let value = Int64(exactly: ticks) else { throw TimelineError.invalidArgument }
        return RationalTime(value: value, timescale: fpsNum)
    }

    static func frameGridMillisecondsFloor(_ frameIndex: Int64, fpsNum: Int32, fpsDen: Int64) throws -> Int64 {
        let ticks = Int128(frameIndex) * Int128(fpsDen) * 1_000
        guard let ms = Int64(exactly: ticks / Int128(fpsNum)) else { throw TimelineError.invalidArgument }
        return ms
    }

    private static func renderedSpanStartTimes(
        _ sessions: [ASSRenderSession],
        frameRate: RationalTime
    ) throws -> [RationalTime] {
        let (fpsNum, fpsDen) = try validateFrameRate(frameRate)
        let ranges = try activeFrameRanges(sessions, fpsNum: fpsNum, fpsDen: fpsDen)
        guard !ranges.isEmpty else { return [] }

        var result = [RationalTime]()
        for (rangeOffset, range) in ranges.enumerated() {
            var hasPrevious = false
            for frameIndex in range {
                try Task.checkCancellation()
                let ms = try frameGridMillisecondsFloor(frameIndex, fpsNum: fpsNum, fpsDen: fpsDen)
                var changed = !hasPrevious
                for session in sessions {
                    let flag = try session.detectFrameChange(at: ms)
                    if flag != 0 { changed = true }
                }
                hasPrevious = true
                if changed {
                    result.append(try frameGridTime(frameIndex, fpsNum: fpsNum, fpsDen: fpsDen))
                }
            }
            // Emit the single clear-screen boundary at each inter-event gap and after the final event.
            let clearTime = try frameGridTime(range.upperBound, fpsNum: fpsNum, fpsDen: fpsDen)
            if rangeOffset < ranges.count - 1 || result.last != clearTime {
                result.append(clearTime)
            }
        }
        return result
    }
}

func assMilliseconds(_ time: RationalTime) throws -> Int64 {
    guard time.timebase.num > 0, time.timebase.den > 0, time.normalizedPTS >= 0 else { throw TimelineError.invalidArgument }
    let ticks = Int128(time.normalizedPTS) * Int128(time.timebase.num) * 1_000
    let scale = Int128(time.timebase.den)
    guard let result = Int64(exactly: (ticks + scale / 2) / scale) else { throw TimelineError.invalidArgument }
    return result
}

/// Evidence supporting the event's composed measurements.
public enum ASSAttributionConfidence: Sendable {
    /// Matched ink at the isolated position.
    case exact
    /// Matched ink displaced by libass collision handling.
    case composedCollisionAdjusted
    /// Higher paint layers hide all rendered ink.
    case occluded
    /// The composed image list could not be partitioned reliably.
    case ambiguous
}

/// Canvas edges in top-left pixel coordinates.
public enum ASSCanvasEdge: Sendable, Hashable {
    /// Minimum x.
    case left
    /// Maximum x.
    case right
    /// Minimum y.
    case top
    /// Maximum y.
    case bottom
}

/// Pixel measurements for one active dialogue event.
public struct ASSInspectedEvent: Sendable {
    /// Zero-based index in the parsed track.
    public let index: Int
    /// Nontransparent pixels in a separate single-event render.
    public let isolatedBounds: CGRect?
    /// Matched ink in the complete layout before occlusion.
    public let composedBounds: CGRect?
    /// Surviving ink after higher layers are applied.
    public let visibleContributionBounds: CGRect?
    /// Number of distinct pixels retaining nonzero contribution, zero if unknown.
    public let visiblePixelCount: Int
    /// Fraction of composed ink pixels completely hidden, zero for empty or unknown ink.
    public let occludedFraction: Double
    /// Edges touched by composed ink, including clipped pixels.
    public let clippedEdges: Set<ASSCanvasEdge>
    /// Whether any composed ink reaches a canvas edge.
    public var isClipped: Bool { !clippedEdges.isEmpty }
    /// Reliability of the match to the composed render.
    public let attributionConfidence: ASSAttributionConfidence
}

/// Scope of a font observation.
public enum ASSGlyphDiagnosticConfidence: Sendable, Hashable {
    /// Direct renderer message.
    case authoritativeLibass
    /// Supplementary UTF-16 mapping against a system font.
    case coreTextBasicMapping
    /// Shaping, substitution or multi-unit text precludes a scalar verdict.
    case complexShapingQualified
}

/// One renderer observation or supplementary system-font check.
public struct ASSFontDiagnostic: Sendable, Hashable {
    /// Requested family, empty for provider messages without a family.
    public let requestedFont: String
    /// Selected face when reported.
    public let resolvedFont: String?
    /// Whether substitution was observed.
    public let isFallback: Bool
    /// Unmapped scalars for this observation, before any subsequent fallback.
    public let missingCharacters: [String]
    /// Source and interpretation of the observation.
    public let confidence: ASSGlyphDiagnosticConfidence
    /// Original renderer message or qualification.
    public let notes: String
}

/// Settings for a lazy, private libass session.
public struct ASSBatchInspectionRequest: Sendable {
    /// Input dialogue and styles.
    public var script: ASSScriptSource
    /// Layout dimensions in pixels.
    public var canvasSize: VideoSize
    /// Explicit or script-derived sample instants.
    public var times: ASSSampleTimes
    /// Session-local font attachments and directories.
    public var fonts: [ASSFontSource]
    /// Optional source for off-clock video.
    public var mediaSource: MediaSource?
    /// Enables video extraction only when a source is also present.
    public var includeCompositedFrame: Bool
    /// Optional video resizing and dithering. RGB conversion uses planar gbrp.
    public var output: ZScaleOutputOptions?
    /// Whether `libass` may resolve missing faces through macOS CoreText system fonts.
    public var allowSystemFontFallback: Bool
    /// Host opt-ins, including the required batch inspection capability.
    public var configuration: PsychoFrameConfiguration

    /// Creates an inspection without opening media or creating native handles.
    public init(script: ASSScriptSource, canvasSize: VideoSize, times: ASSSampleTimes = .midpoints,
                fonts: [ASSFontSource] = [], mediaSource: MediaSource? = nil, includeCompositedFrame: Bool = false,
                output: ZScaleOutputOptions? = nil, allowSystemFontFallback: Bool = true,
                configuration: PsychoFrameConfiguration = .init()) {
        self.script = script
        self.canvasSize = canvasSize
        self.times = times
        self.fonts = fonts
        self.mediaSource = mediaSource
        self.includeCompositedFrame = includeCompositedFrame
        self.output = output
        self.allowSystemFontFallback = allowSystemFontFallback
        self.configuration = configuration
    }
}

/// One pull from a subtitle inspection.
public struct ASSInspectionSample: Sendable {
    /// Requested presentation time.
    public let time: RationalTime
    /// Active events in paint order.
    public let events: [ASSInspectedEvent]
    /// Newly observed messages and local mapping checks.
    public let fontDiagnostics: [ASSFontDiagnostic]
    /// Opaque RGBA video with the complete subtitle stack, when enabled.
    public let compositedFrame: HostPixelBufferInput?
    /// Actual decoded picture provenance, absent for subtitle-only inspection.
    public let videoProvenance: ProcessingProvenance?
}

/// Aggregated inspection with bounded retention.
public struct ASSBatchInspectionReport: Sendable {
    /// Samples in pull order.
    public let samples: [ASSInspectionSample]
    /// Unique observations in first-seen order.
    public let fontDiagnostics: [ASSFontDiagnostic]
    /// Number of event observations touching a canvas edge.
    public let clippedEventCount: Int
    /// Number of event observations displaced in the composed layout.
    public let collisionCount: Int
    /// Cumulative work, absent when no extractor was created.
    public let videoStatistics: FrameExtractionStatistics?
    /// Script identity and rendering environment.
    public let provenance: ProcessingProvenance
}

extension PsychoFrameTools {
    /// Renders exactly one sample per pull. Requires ``PsychoFrameCapability/assBatchInspection``.
    public static func inspectASS(_ request: ASSBatchInspectionRequest) -> AsyncThrowingStream<ASSInspectionSample, Error> {
        let cursor = ASSInspectionCursor(request)
        return assStream { try await cursor.next() }
    }

    /// Collects up to 10,000 samples, 100,000 event observations and 256 MiB of video.
    /// Use ``inspectASS(_:)`` for larger runs.
    public static func inspectASSBatch(_ request: ASSBatchInspectionRequest) async throws -> ASSBatchInspectionReport {
        let cursor = ASSInspectionCursor(request)
        var samples = [ASSInspectionSample]()
        var seen = Set<ASSFontDiagnostic>()
        var diagnostics = [ASSFontDiagnostic]()
        var clipped = 0
        var collisions = 0
        var count = 0
        var bytes = 0
        for try await sample in assStream({ try await cursor.next() }) {
            bytes += sample.compositedFrame?.data.count ?? 0
            count += sample.events.count
            guard samples.count < 10_000, count <= 100_000, bytes <= 256 * 1_024 * 1_024 else {
                throw FrameExtractionError.budgetExceeded
            }
            for event in sample.events {
                if event.isClipped { clipped += 1 }
                if let bounds = event.composedBounds, bounds != event.isolatedBounds { collisions += 1 }
            }
            diagnostics += sample.fontDiagnostics.filter { seen.insert($0).inserted }
            samples.append(sample)
        }
        try Task.checkCancellation()
        return ASSBatchInspectionReport(samples: samples, fontDiagnostics: diagnostics, clippedEventCount: clipped,
                                        collisionCount: collisions, videoStatistics: await cursor.statistics,
                                        provenance: try await cursor.provenance())
    }
}

func assStream<Element: Sendable>(_ pull: @escaping @Sendable () async throws -> Element?) -> AsyncThrowingStream<Element, Error> {
    AsyncThrowingStream(unfolding: {
        try Task.checkCancellation()
        let job = Task(priority: .background) { try await pull() }
        return try await withTaskCancellationHandler {
            let value = try await job.value
            try Task.checkCancellation()
            return value
        } onCancel: { job.cancel() }
    })
}

private actor ASSInspectionCursor {
    let request: ASSBatchInspectionRequest
    private var session: ASSRenderSession?
    private var times = [RationalTime]()
    private var index = 0
    private var extractor: FrameExtractor?
    private var video: ExtractionCursor?
    private var record: ProcessingProvenance?
    private var pulling = false

    init(_ request: ASSBatchInspectionRequest) { self.request = request }

    var statistics: FrameExtractionStatistics? { extractor?.statistics }

    func provenance() throws -> ProcessingProvenance {
        guard let record else { throw CancellationError() }
        return record
    }

    private func prepare() throws {
        let renderer = try ASSRenderSession(
            request.script,
            request.canvasSize,
            request.fonts,
            request.configuration,
            allowSystemFontFallback: request.allowSystemFontFallback
        )
        times = try request.times.resolve([renderer])
        record = renderer.provenance()
        session = renderer
        if request.includeCompositedFrame, let source = request.mediaSource, !times.isEmpty {
            let extractor = FrameExtractor(configuration: .init(source: source))
            self.extractor = extractor
            let sorted = zip(times, times.dropFirst()).allSatisfy { $0 <= $1 }
            if sorted { video = ExtractionCursor(extractor, requests: try times.map(videoRequest)) }
        }
    }

    private func videoRequest(_ time: RationalTime) throws -> FrameExtractionRequest {
        let options = request.output
        guard options?.pixelFormat == nil || options?.pixelFormat == "gbrp" else { throw PixelBufferError.invalidFormat }
        let size = options?.size ?? request.canvasSize
        try ASSRenderSession.validate(size)
        return .init(target: .pts(time), output: .init(size: size, kernel: options?.kernel ?? .spline36,
                                                      dither: options?.dither ?? .none, pixelFormat: "gbrp"))
    }

    func next() async throws -> ASSInspectionSample? {
        guard !pulling else { throw TimelineError.invalidArgument }
        pulling = true
        defer { pulling = false }
        do {
            try Task.checkCancellation()
            if record == nil { try prepare() }
            guard index < times.count, let session else { self.session = nil; return nil }
            let time = times[index]
            var picture: ExtractedFrameResult?
            if let extractor {
                let cursor = try video ?? ExtractionCursor(extractor, requests: [videoRequest(time)])
                picture = try await cursor.pull()
                guard picture != nil else { throw FrameExtractionError.outOfRange }
            }
            try Task.checkCancellation()
            let sample = try autoreleasepool {
                try session.inspect(time, picture: picture)
            }
            index += 1
            return sample
        } catch {
            session = nil
            video = nil
            try Task.checkCancellation()
            throw error
        }
    }
}

// The bridge formats va_list messages synchronously on the rendering thread.
private final class ASSLog {
    var records = [ASSFontDiagnostic]()

    func capture<T>(_ body: () throws -> T) rethrows -> T {
        reel_ass_set_thread_sink(Unmanaged.passUnretained(self).toOpaque())
        defer { reel_ass_set_thread_sink(nil) }
        return try body()
    }

    func record(_ message: String) {
        let lower = message.lowercased()
        guard lower.contains("fontselect") || lower.contains("font provider") || lower.contains("glyph")
                || lower.contains("failed to find") || lower.contains("fallback") else { return }
        let family = message.components(separatedBy: "(").dropFirst().first?
            .prefix { $0 != "," && $0 != ")" } ?? ""
        let selection = message.components(separatedBy: " -> ").dropFirst().first
        let face = selection?.components(separatedBy: ", ").last
        let requested = String(family)
        let normalized = requested.lowercased().filter(\.isLetter)
        let fallback = lower.contains("fallback") || lower.contains("not found")
            || (!normalized.isEmpty && face.map { !$0.lowercased().filter(\.isLetter).hasPrefix(normalized) } == true)
        var missing = [String]()
        if let start = lower.range(of: "0x") {
            let hex = lower[start.upperBound...].prefix(while: \.isHexDigit)
            if let number = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(number) { missing.append(String(scalar)) }
        }
        records.append(.init(requestedFont: requested, resolvedFont: face, isFallback: fallback,
                             missingCharacters: missing, confidence: .authoritativeLibass, notes: message))
    }

    func supplement(_ event: ASS_Event, track: ASS_Track) {
        guard event.Style >= 0, event.Style < track.n_styles, let name = track.styles[Int(event.Style)].FontName,
              let raw = event.Text else { return }
        let family = String(cString: name)
        let dialogue = String(cString: raw)
        // Vector drawing commands are not glyphs in the style face.
        guard dialogue.range(of: #"\p[1-9]"#, options: .regularExpression) == nil else { return }
        let text = dialogue.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\\[nNh]"#, with: " ", options: .regularExpression)
        guard !text.isEmpty else { return }
        let font = CTFontCreateWithName(family as CFString, 24, nil)
        let units = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count)
        let string = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font])
        let line = CTLineCreateWithAttributedString(string)
        let complex = CTLineGetGlyphCount(line) != units.count || units.count != text.count
            || text.unicodeScalars.contains { $0.value >= 0x300 || $0.properties.canonicalCombiningClass != .notReordered }
            || ["fi", "fl", "ff"].contains(where: text.contains)
        let missing = complex ? [] : units.indices.compactMap { glyphs[$0] == 0 ? Unicode.Scalar(units[$0]).map(String.init) : nil }
        let resolved = CTFontCopyFamilyName(font) as String
        records.append(.init(requestedFont: family, resolvedFont: resolved,
                             isFallback: resolved.caseInsensitiveCompare(family) != .orderedSame,
                             missingCharacters: missing, confidence: complex ? .complexShapingQualified : .coreTextBasicMapping,
                             notes: complex ? "Shaped system line. Scalar coverage is inconclusive."
                                : "System style face only. Libass overrides and private fonts may differ."))
    }

    func drain() -> [ASSFontDiagnostic] {
        defer { records = [] }
        return records
    }
}

private let batchMessageHandler: reel_ass_message_handler = { _, message, sink in
    guard let message, let sink else { return }
    Unmanaged<ASSLog>.fromOpaque(sink).takeUnretainedValue().record(String(cString: message))
}

// Non-Sendable. Each cursor confines its session, including all image borrows, to synchronous actor work.
final class ASSRenderSession {
    private let library: OpaquePointer
    private let renderer: OpaquePointer
    private let track: UnsafeMutablePointer<ASS_Track>
    private var single: UnsafeMutablePointer<ASS_Track>?
    private let log: ASSLog
    private let script: Data
    let allowSystemFontFallback: Bool
    let size: VideoSize
    let fingerprint: String
    var events: UnsafeBufferPointer<ASS_Event> {
        UnsafeBufferPointer(start: track.pointee.events, count: Int(track.pointee.n_events))
    }

    static func validate(_ size: VideoSize, maxWidth: Int = 16_384, maxHeight: Int = 16_384, maxPixels: Int = 33_554_432) throws {
        guard (1...maxWidth).contains(size.width), (1...maxHeight).contains(size.height),
              size.width * size.height <= maxPixels else { throw PixelBufferError.invalidDimensions }
    }

    init(_ source: ASSScriptSource, _ size: VideoSize, _ fonts: [ASSFontSource], _ configuration: PsychoFrameConfiguration,
         allowSystemFontFallback: Bool = true, maxWidth: Int = 16_384, maxHeight: Int = 16_384, maxPixels: Int = 33_554_432) throws {
        try Task.checkCancellation()
        guard configuration.isEnabled(.assBatchInspection) else { throw ASSInspectionError.capabilityDisabled(.assBatchInspection) }
        try Self.validate(size, maxWidth: maxWidth, maxHeight: maxHeight, maxPixels: maxPixels)
        let data = try source.bytes()
        self.allowSystemFontFallback = allowSystemFontFallback
        self.size = size
        script = data
        fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let log = ASSLog()
        self.log = log
        guard let lib = ass_library_init() else { throw SubtitleError.libraryUnavailable }
        library = lib
        reel_ass_install_message_handler(lib, batchMessageHandler)
        do {
            track = try log.capture {
                ass_set_extract_fonts(lib, 1)
                try Self.register(fonts, library: lib)
                return try Self.parse(data, library: lib)
            }
        } catch {
            ass_library_done(lib)
            throw error
        }
        guard let handle = log.capture({ ass_renderer_init(lib) }) else {
            ass_free_track(track)
            ass_library_done(lib)
            throw SubtitleError.rendererUnavailable
        }
        renderer = handle
        log.capture {
            if allowSystemFontFallback {
                ass_set_fonts(handle, nil, "Helvetica Neue", Int32(ASS_FONTPROVIDER_CORETEXT.rawValue), nil, 1)
            } else {
                ass_set_fonts(handle, nil, nil, Int32(ASS_FONTPROVIDER_NONE.rawValue), nil, 0)
            }
            ass_set_hinting(handle, ASS_HINTING_NONE)
            ass_set_shaper(handle, ASS_SHAPING_COMPLEX)
            ass_set_frame_size(handle, Int32(size.width), Int32(size.height))
            ass_set_storage_size(handle, Int32(size.width), Int32(size.height))
            ass_set_pixel_aspect(handle, 1)
        }
    }

    deinit {
        if let single { ass_free_track(single) }
        ass_free_track(track)
        ass_renderer_done(renderer)
        ass_library_done(library)
    }

    private static func parse(_ data: Data, library: OpaquePointer) throws -> UnsafeMutablePointer<ASS_Track> {
        var bytes = data
        let parsed = bytes.withUnsafeMutableBytes { raw -> UnsafeMutablePointer<ASS_Track>? in
            guard !raw.isEmpty, let base = raw.baseAddress else { return nil }
            return ass_read_memory(library, base.assumingMemoryBound(to: CChar.self), raw.count, "UTF-8")
        }
        guard let parsed else { throw SubtitleError.parseFailed("Invalid ASS script") }
        return parsed
    }

    private static func register(_ sources: [ASSFontSource], library: OpaquePointer) throws {
        // libass has a single directory slot. Load additional directories as private attachments.
        var directorySet = false
        for source in sources {
            try Task.checkCancellation()
            switch source {
            case .data(let name, let bytes): try add(name, bytes, library)
            case .directory(let url):
                guard url.isFileURL, try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    throw TimelineError.invalidArgument
                }
                if !directorySet {
                    ass_set_fonts_dir(library, url.path)
                    directorySet = true
                    continue
                }
                for file in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                    where ["ttf", "otf", "ttc", "otc"].contains(file.pathExtension.lowercased()) {
                    try Task.checkCancellation()
                    try add(file.lastPathComponent, Data(contentsOf: file), library)
                }
            }
        }
    }

    private static func add(_ name: String, _ data: Data, _ library: OpaquePointer) throws {
        guard !data.isEmpty, let length = Int32(exactly: data.count) else { throw SubtitleError.emptyFontData(name) }
        data.withUnsafeBytes { raw in
            ass_add_font(library, name, raw.baseAddress?.assumingMemoryBound(to: CChar.self), length)
        }
    }

    func provenance(candidate: String? = nil) -> ProcessingProvenance {
        let time = RationalTime(rawPTS: 0, timebase: .init(1, 1_000))
        let identity = FrameIdentity(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: time,
                                     presentationIndex: 0, decoderInstanceID: UUID(), decodePath: .offClockSoftware,
                                     timestampProvenance: .pts, timingConfidence: .exact)
        let version = ass_library_version()
        let renderer = String(format: "libass %x.%x.%x", version >> 28, (version >> 20) & 255, (version >> 12) & 255)
        return .init(source: .init(streamID: "ASS", fingerprint: fingerprint + (candidate.map { ":" + $0 } ?? ""), identity: identity),
                     decode: .init(path: .offClockSoftware, pixelFormat: "ASS", bitDepth: 8, av1FilmGrainApplied: false),
                     color: .init(), processing: .init(resize: size),
                     precision: .init(intermediateFormat: "ASS_Image", outputFormat: "rgba8"),
                     environment: .init(renderer: renderer), result: .init(measurementDomain: .normalizedRGB))
    }

    private func images(_ source: UnsafeMutablePointer<ASS_Track>, _ time: Int64) throws -> [ASS_Image] {
        try Task.checkCancellation()
        var node = log.capture { ass_render_frame(renderer, source, time, nil) }
        var list = [ASS_Image]()
        while let image = node?.pointee {
            node = image.next
            guard image.w > 0, image.h > 0, image.color & 255 != 255, image.bitmap != nil else { continue }
            guard image.dst_x >= 0, image.dst_y >= 0, Int(image.dst_x) + Int(image.w) <= size.width,
                  Int(image.dst_y) + Int(image.h) <= size.height else { throw PixelBufferError.invalidDimensions }
            list.append(image)
        }
        return list
    }

    func bitmap(_ time: Int64) throws -> Data {
        defer { _ = log.drain() }
        return try rgba(images(track, time), picture: nil).data
    }

    func detectFrameChange(at time: Int64) throws -> Int32 {
        try Task.checkCancellation()
        var detectChange: Int32 = 0
        _ = log.capture { ass_render_frame(renderer, track, time, &detectChange) }
        return detectChange
    }

    func renderImagesWithChange(at time: Int64) throws -> ([ASS_Image], Int32) {
        try Task.checkCancellation()
        defer { _ = log.drain() }
        var detectChange: Int32 = 0
        var node = log.capture { ass_render_frame(renderer, track, time, &detectChange) }
        var list = [ASS_Image]()
        while let image = node?.pointee {
            node = image.next
            guard image.w > 0, image.h > 0, image.color & 255 != 255, image.bitmap != nil else { continue }
            list.append(image)
        }
        return (list, detectChange)
    }
}

private struct ASSInk {
    var bounds = CGRect.null
    var count = 0

    mutating func add(_ x: Int, _ y: Int) {
        count += 1
        bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
    }

    var rect: CGRect? { bounds.isNull ? nil : bounds }

    func edges(_ size: VideoSize) -> Set<ASSCanvasEdge> {
        guard let rect else { return [] }
        var edges = Set<ASSCanvasEdge>()
        if rect.minX <= 0 { edges.insert(.left) }
        if rect.minY <= 0 { edges.insert(.top) }
        if rect.maxX >= CGFloat(size.width) { edges.insert(.right) }
        if rect.maxY >= CGFloat(size.height) { edges.insert(.bottom) }
        return edges
    }
}

private extension ASS_Image {
    // The last mask row is only w bytes long, even when stride is wider.
    func pixels(_ body: (Int, Int, Int) -> Void) throws {
        guard let bitmap else { return }
        let opacity = 255 - Int(color & 255)
        for row in 0..<Int(h) {
            if row.isMultiple(of: 64) { try Task.checkCancellation() }
            let line = bitmap.advanced(by: row * Int(stride))
            for column in 0..<Int(w) where line[column] != 0 {
                let alpha = (Int(line[column]) * opacity + 127) / 255
                if alpha > 0 { body(Int(dst_x) + column, Int(dst_y) + row, alpha) }
            }
        }
    }
}

// Compare actual masks, including color and relative placement, allowing only vertical collision translation.
private struct ASSMask {
    let x: Int32
    let y: Int32
    let color: UInt32
    let width: Int32
    let height: Int32
    let data: Data

    init(_ image: ASS_Image) throws {
        x = image.dst_x
        y = image.dst_y
        color = image.color
        width = image.w
        height = image.h
        var bytes = Data()
        if let bitmap = image.bitmap {
            for row in 0..<Int(height) {
                if row.isMultiple(of: 64) { try Task.checkCancellation() }
                bytes.append(bitmap.advanced(by: row * Int(image.stride)), count: Int(width))
            }
        }
        data = bytes
    }

    func matches(_ other: ASSMask, offset: Int32) -> Bool {
        x == other.x && y + offset == other.y && width == other.width && height == other.height
            && color == other.color && data == other.data
    }
}

private extension ASSRenderSession {
    struct Isolation {
        let index: Int
        let masks: [ASSMask]
        let bounds: CGRect?
    }

    func isolate(_ index: Int, at time: Int64, compareMasks: Bool) throws -> Isolation {
        if single == nil { single = try log.capture { try Self.parse(script, library: library) } }
        guard let single, index < single.pointee.n_events, let base = single.pointee.events else {
            throw SubtitleError.parseFailed("Inconsistent event table")
        }
        // Borrow one entry without copying or freeing its private collision state.
        let count = single.pointee.n_events
        single.pointee.events = base.advanced(by: index)
        single.pointee.n_events = 1
        defer {
            single.pointee.events = base
            single.pointee.n_events = count
        }
        let list = try images(single, time)
        var ink = ASSInk()
        for image in list { try image.pixels { x, y, _ in ink.add(x, y) } }
        return try Isolation(index: index, masks: compareMasks ? list.map(ASSMask.init) : [], bounds: ink.rect)
    }

    func inspect(_ time: RationalTime, picture: ExtractedFrameResult?) throws -> ASSInspectionSample {
        let ms = try assMilliseconds(time)
        let events = events
        let active = try events.indices.filter { index in
            try Task.checkCancellation()
            let event = events[index]
            return event.Start <= ms && Int128(ms) - Int128(event.Start) < Int128(event.Duration)
        }.sorted { (events[$0].Layer, events[$0].ReadOrder) < (events[$1].Layer, events[$1].ReadOrder) }
        if allowSystemFontFallback {
            for index in active {
                try Task.checkCancellation()
                log.supplement(events[index], track: track.pointee)
            }
        }
        // A surviving event may retain a collision offset from an earlier sample.
        let isolated = try active.map { try isolate($0, at: ms, compareMasks: active.count > 1) }
        let list = try images(track, ms)
        let measurements = try measure(active, isolated, list)
        let frame = try picture.map { try rgba(list, picture: $0.frame) }
        return ASSInspectionSample(time: time, events: measurements, fontDiagnostics: log.drain(),
                                   compositedFrame: frame, videoProvenance: picture?.provenance)
    }

    func measure(_ active: [Int], _ isolated: [Isolation], _ list: [ASS_Image]) throws -> [ASSInspectedEvent] {
        guard !active.isEmpty else { return [] }
        var ranges = [Range<Int>]()
        var offset = 0
        for item in isolated {
            try Task.checkCancellation()
            let end = offset + item.masks.count
            guard end <= list.count else { return ambiguous(isolated) }
            let group = list[offset..<end]
            if let first = item.masks.first, let head = group.first {
                let delta = head.dst_y - first.y
                for (mask, image) in zip(item.masks, group) {
                    guard try mask.matches(ASSMask(image), offset: delta) else { return ambiguous(isolated) }
                }
            }
            ranges.append(offset..<end)
            offset = end
        }
        if active.count == 1 { ranges = [list.indices] } else if offset != list.count { return ambiguous(isolated) }

        var transmission = [UInt8](repeating: 255, count: active.count > 1 ? size.width * size.height : 0)
        var result = [ASSInspectedEvent]()
        for slot in active.indices.reversed() {
            try Task.checkCancellation()
            var coverage = [Int: Int]()
            for image in list[ranges[slot]] {
                try image.pixels { x, y, alpha in
                    let key = y * size.width + x
                    let previous = coverage[key] ?? 0
                    coverage[key] = alpha + (previous * (255 - alpha) + 127) / 255
                }
            }
            var ink = ASSInk()
            var visible = ASSInk()
            for (ordinal, pixel) in coverage.enumerated() {
                if ordinal.isMultiple(of: 4_096) { try Task.checkCancellation() }
                let (key, alpha) = pixel
                let x = key % size.width
                let y = key / size.width
                ink.add(x, y)
                if transmission.isEmpty { continue }
                let remaining = Int(transmission[key])
                if alpha * remaining >= 128 { visible.add(x, y) }
                transmission[key] = UInt8((remaining * (255 - alpha) + 127) / 255)
            }
            if transmission.isEmpty { visible = ink }
            let original = isolated[slot].bounds
            let confidence: ASSAttributionConfidence = ink.count > 0 && visible.count == 0
                ? .occluded : (original == ink.rect ? .exact : .composedCollisionAdjusted)
            result.append(.init(index: active[slot], isolatedBounds: original, composedBounds: ink.rect,
                                visibleContributionBounds: visible.rect, visiblePixelCount: visible.count,
                                occludedFraction: ink.count == 0 ? 0 : 1 - Double(visible.count) / Double(ink.count),
                                clippedEdges: ink.edges(size), attributionConfidence: confidence))
        }
        return result.reversed()
    }

    func ambiguous(_ isolated: [Isolation]) -> [ASSInspectedEvent] {
        isolated.map {
            .init(index: $0.index, isolatedBounds: $0.bounds, composedBounds: nil, visibleContributionBounds: nil,
                  visiblePixelCount: 0, occludedFraction: 0, clippedEdges: [], attributionConfidence: .ambiguous)
        }
    }

    func rgba(_ list: [ASS_Image], picture: SoftwareVideoFrame?) throws -> HostPixelBufferInput {
        var bytes = Data(count: size.width * size.height * 4)
        try bytes.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
            for image in list {
                let red = Int(image.color >> 24)
                let green = Int((image.color >> 16) & 255)
                let blue = Int((image.color >> 8) & 255)
                try image.pixels { x, y, alpha in
                    let start = (y * size.width + x) * 4
                    func blend(_ channel: Int, _ value: Int) {
                        let old = Int(pixels[start + channel])
                        pixels[start + channel] = UInt8((value * alpha + old * (255 - alpha) + 127) / 255)
                    }
                    blend(0, red)
                    blend(1, green)
                    blend(2, blue)
                    blend(3, 255)
                }
            }
        }
        if let picture { bytes = try composite(bytes, onto: picture) }
        let output = picture?.codedSize ?? size
        return try .init(size: output, storage: .rgba8, data: bytes, bytesPerRow: output.width * 4,
                         alphaMode: .premultiplied, color: picture?.colorProvenance.effective ?? .init())
    }

    func composite(_ overlay: Data, onto frame: SoftwareVideoFrame) throws -> Data {
        guard frame.chromaSubsampling == .rgb, frame.planes.count == 3,
              frame.planes.allSatisfy({ $0.bitDepth == 8 }) else { throw PixelBufferError.invalidFormat }
        let target = frame.codedSize
        var result = Data(count: target.width * target.height * 4)
        try overlay.withUnsafeBytes { (ink: UnsafeRawBufferPointer) in
            try result.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
                for row in 0..<target.height {
                    try Task.checkCancellation()
                    let source = row * size.height / target.height * size.width
                    for channel in 0..<3 {
                        frame.withRow(plane: channel, row: row) { samples in
                            for x in 0..<target.width {
                                let input = (source + x * size.width / target.width) * 4
                                let output = (row * target.width + x) * 4
                                let video = (Int(samples[x]) * (255 - Int(ink[input + 3])) + 127) / 255
                                pixels[output + channel] = UInt8(clamping: Int(ink[input + channel]) + video)
                                pixels[output + 3] = 255
                            }
                        }
                    }
                }
            }
        }
        return result
    }
}
