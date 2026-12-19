import Foundation
import ReelCore
import ReelEngine

/// How to compare each candidate with the first picture of its run.
public enum DuplicateDetectionMode: Sendable, Hashable {
    /// Require equal SHA-256 digests over every active row of every plane.
    case exactChecksum
    /// Require both the mean and peak absolute normalized luma differences to be within the given limits.
    case nearDuplicate(maxMeanAbsoluteLumaDelta: Double, maxPeakLumaDelta: Double)
}

/// Settings for a single off-clock pass over a file, DVD title or Blu-ray playlist.
public struct BlackDuplicateScanRequest: Sendable {
    /// Media selection to decode independently of playback.
    public let source: MediaSource
    /// Inclusive bounds on transformed frame start times. Omit to scan the entire source.
    public let timeRange: ClosedRange<RationalTime>?
    /// Temporal processing applied before selecting and measuring frames.
    public let transform: SourceTransform
    /// Color corrections resolved by the extractor before luma normalization.
    public let colorOverride: ColorOverride?
    /// Largest normalized luma considered black, from zero through one.
    public let blackLumaThreshold: Double
    /// Minimum fraction of analyzed pixels that must be black, from zero through one.
    public let blackPixelFractionThreshold: Double
    /// Minimum consecutive black pictures required to report a span.
    public let minimumBlackRunFrames: Int
    /// Top-left luma area for black and near comparisons. Rectangles inside the unit square are
    /// normalized, others use pixels. Edges round outward and clip to the picture. Digests always cover all planes.
    public let analysisRect: CGRect?
    /// Comparison applied to each potential duplicate.
    public let duplicateDetectionMode: DuplicateDetectionMode
    /// Minimum consecutive matches after the reference, excluding the reference itself.
    public let minimumDuplicateCount: Int
    /// Interpret 16 significant bits as IEEE binary16 instead of unsigned integer codes.
    /// Use for untagged half-float planes. Float32 planes are always read as floating point.
    public let usesFloat16Luma: Bool

    /// Creates a lazy scan. Thresholds must be in 0...1, counts positive and the analysis area nonempty.
    public init(
        source: MediaSource, timeRange: ClosedRange<RationalTime>? = nil,
        transform: SourceTransform = .none, colorOverride: ColorOverride? = nil,
        blackLumaThreshold: Double = 0.05, blackPixelFractionThreshold: Double = 0.98,
        minimumBlackRunFrames: Int = 1, analysisRect: CGRect? = nil,
        duplicateDetectionMode: DuplicateDetectionMode = .exactChecksum,
        minimumDuplicateCount: Int = 1, usesFloat16Luma: Bool = false
    ) {
        self.source = source
        self.timeRange = timeRange
        self.transform = transform
        self.colorOverride = colorOverride
        self.blackLumaThreshold = blackLumaThreshold
        self.blackPixelFractionThreshold = blackPixelFractionThreshold
        self.minimumBlackRunFrames = minimumBlackRunFrames
        self.analysisRect = analysisRect
        self.duplicateDetectionMode = duplicateDetectionMode
        self.minimumDuplicateCount = minimumDuplicateCount
        self.usesFloat16Luma = usesFloat16Luma
    }

    fileprivate func validate() throws {
        let unit = 0.0...1.0
        guard unit.contains(blackLumaThreshold), unit.contains(blackPixelFractionThreshold),
              minimumBlackRunFrames > 0, minimumDuplicateCount > 0 else { throw TimelineError.invalidArgument }
        if case let .nearDuplicate(mean, peak) = duplicateDetectionMode {
            guard unit.contains(mean), unit.contains(peak) else { throw TimelineError.invalidArgument }
        }
        if let timeRange {
            for time in [timeRange.lowerBound, timeRange.upperBound] {
                guard time.timebase.num > 0, time.timebase.den > 0 else { throw TimelineError.invalidArgument }
            }
        }
        if let rect = analysisRect {
            guard rect.width > 0, rect.height > 0, rect.minX.isFinite, rect.minY.isFinite,
                  rect.maxX.isFinite, rect.maxY.isFinite else { throw TimelineError.invalidArgument }
        }
    }
}

/// A maximal contiguous span meeting the black pixel and length thresholds.
public struct BlackFrameSpan: Sendable, Hashable {
    /// Zero-based output ordinal of the first black picture.
    public let startFrameIndex: Int
    /// Inclusive output ordinal of the last black picture.
    public let endFrameIndex: Int
    /// Presentation start of the first black picture.
    public let startPTS: RationalTime
    /// Presentation start of the last black picture.
    public let endPTS: RationalTime
    /// Number of black pictures in this span.
    public let frameCount: Int
    /// Elapsed presentation time including the last picture's display interval.
    public let duration: RationalTime
    /// Mean across all analyzed samples in the span, including nonblack samples.
    public let meanNormalizedLuma: Double
    /// Brightest analyzed sample in the span.
    public let maxNormalizedLuma: Double
    /// Source and transform trace of the first black picture.
    public let firstFrameIdentity: FrameIdentity
    /// Source and transform trace of the last black picture.
    public let lastFrameIdentity: FrameIdentity
}

/// A reference picture followed by one or more consecutive matches to that reference.
public struct DuplicateFrameRun: Sendable, Hashable {
    /// Zero-based output ordinal of the reference.
    public let referenceFrameIndex: Int
    /// Presentation start of the reference.
    public let referencePTS: RationalTime
    /// Source and transform trace of the reference.
    public let referenceIdentity: FrameIdentity
    /// Output ordinal of the first matching picture after the reference.
    public let duplicateStartFrameIndex: Int
    /// Inclusive output ordinal of the last match.
    public let duplicateEndFrameIndex: Int
    /// Number of matches, excluding the reference.
    public let duplicateCount: Int
    /// Number of pictures including the reference.
    public var totalRunLength: Int { duplicateCount + 1 }
    /// Elapsed presentation time from the reference through the last match's display interval.
    public let duration: RationalTime
    /// Whether every match has the same all-plane SHA-256 as the reference.
    public let isBitExact: Bool
    /// Largest frame mean absolute normalized luma difference accepted in near mode, otherwise zero.
    public let maxObservedLumaMAD: Double
    /// Largest absolute normalized sample difference accepted in near mode, otherwise zero.
    public let maxObservedLumaPeakDelta: Double
}

/// One frame of progress or the final flush. Each completed detection appears exactly once.
public struct BlackDuplicateScanUpdate: Sendable {
    /// Span just closed by a nonblack frame or the end of input.
    public let blackSpan: BlackFrameSpan?
    /// Run just closed by a mismatch or the end of input.
    public let duplicateRun: DuplicateFrameRun?
    /// Cumulative number of in-range pictures analyzed.
    public let totalFramesScanned: Int
    /// Cumulative black pictures in reported spans.
    public let totalBlackFrames: Int
    /// Cumulative matches in reported runs, excluding references.
    public let totalDuplicateFrames: Int
    /// Extraction evidence on the first in-range picture only.
    public let provenance: ProcessingProvenance?
    /// True on the final flush, including for an empty selection.
    public let isFinal: Bool
}

/// All qualifying detections in presentation order, without decoded pixel storage.
public struct BlackDuplicateScanReport: Sendable {
    /// Maximal black spans meeting the requested minimum length.
    public let blackSpans: [BlackFrameSpan]
    /// Maximal runs meeting the requested minimum match count.
    public let duplicateRuns: [DuplicateFrameRun]
    /// Number of pictures analyzed within the selected interval.
    public let totalFramesScanned: Int
    /// Number of pictures in reported black spans.
    public let totalBlackFrames: Int
    /// Number of matches in reported runs, excluding reference pictures.
    public let totalDuplicateFrames: Int
    /// Extraction evidence for the first analyzed picture, or nil for an empty interval.
    public let provenance: ProcessingProvenance?
}

extension PsychoFrameTools {
    /// Pulls one update at a time without decoding ahead. Cancelling the next pull interrupts native reads.
    public static func streamBlackAndDuplicateScan(
        _ request: BlackDuplicateScanRequest
    ) -> AsyncThrowingStream<BlackDuplicateScanUpdate, Error> {
        let cursor = BlackDuplicateCursor(request)
        return AsyncThrowingStream(unfolding: {
            try Task.checkCancellation()
            let job = Task(priority: .background) { try await cursor.next() }
            return try await withTaskCancellationHandler {
                let update = try await job.value
                try Task.checkCancellation()
                return update
            } onCancel: {
                job.cancel()
                cursor.interrupt.abort()
            }
        })
    }

    /// Collects detections in one pass. Memory grows with reported runs and spans, not the frame count.
    public static func scanBlackAndDuplicateFrames(
        _ request: BlackDuplicateScanRequest
    ) async throws -> BlackDuplicateScanReport {
        var spans = [BlackFrameSpan]()
        var runs = [DuplicateFrameRun]()
        var provenance: ProcessingProvenance?
        for try await update in streamBlackAndDuplicateScan(request) {
            try Task.checkCancellation()
            if let span = update.blackSpan { spans.append(span) }
            if let run = update.duplicateRun { runs.append(run) }
            if let first = update.provenance { provenance = first }
            if update.isFinal {
                return BlackDuplicateScanReport(
                    blackSpans: spans, duplicateRuns: runs, totalFramesScanned: update.totalFramesScanned,
                    totalBlackFrames: update.totalBlackFrames, totalDuplicateFrames: update.totalDuplicateFrames,
                    provenance: provenance)
            }
        }
        throw CancellationError()
    }
}

private actor BlackDuplicateCursor {
    nonisolated let interrupt: ReadInterrupt
    private var reader: ExtractionCursor?
    private var accumulator: BlackDuplicateAccumulator?
    private let request: BlackDuplicateScanRequest

    init(_ request: BlackDuplicateScanRequest) {
        self.request = request
        let extractor = FrameExtractor(configuration: .init(
            source: request.source, transform: request.transform,
            defaultColorOverride: request.colorOverride ?? .init()))
        let cursor = ExtractionCursor(extractor)
        reader = cursor
        interrupt = cursor.interrupt
    }

    func next() async throws -> BlackDuplicateScanUpdate? {
        guard let reader else { return nil }
        do {
            try Task.checkCancellation()
            if accumulator == nil { accumulator = try BlackDuplicateAccumulator(request) }
            let sample = try await reader.nextScanSample(in: request.timeRange)
            try Task.checkCancellation()
            return try autoreleasepool {
                guard let sample else {
                    self.reader = nil
                    defer { accumulator = nil }
                    return try accumulator?.finish()
                }
                return try accumulator?.append(sample.result.frame, end: sample.end, provenance: sample.result.provenance)
            }
        } catch {
            self.reader = nil
            accumulator = nil
            try Task.checkCancellation()
            throw error
        }
    }
}

private extension ExtractionCursor {
    // Keep native pictures on the decoder actor. Only the owned software copy crosses isolation.
    func nextScanSample(in range: ClosedRange<RationalTime>?) async throws -> (result: ExtractedFrameResult, end: RationalTime)? {
        while let picture = try await nextPicture() {
            try Task.checkCancellation()
            let result = try autoreleasepool {
                try picture.result(.init(target: .frameIndex(picture.ordinal)),
                                   configuration: session.configuration, scaler: PictureScaler())
            }
            let interval = result.frame.identity.transformedInterval
            let pts = interval?.lowerBound ?? result.frame.identity.normalizedTimelinePTS
            if let range {
                if scanTimePrecedes(pts, range.lowerBound) { continue }
                if scanTimePrecedes(range.upperBound, pts) { return nil }
            }
            return (result, interval?.upperBound ?? picture.end)
        }
        return nil
    }
}

// RationalTime's total order breaks ties by representation. Inclusive selection needs only elapsed time.
private func scanTimePrecedes(_ lhs: RationalTime, _ rhs: RationalTime) -> Bool {
    Int128(lhs.normalizedPTS) * Int128(lhs.timebase.num) * Int128(rhs.timebase.den)
        < Int128(rhs.normalizedPTS) * Int128(rhs.timebase.num) * Int128(lhs.timebase.den)
}

private struct ScanLumaPlane {
    let frame: SoftwareVideoFrame
    let columns: Range<Int>
    let rows: Range<Int>
    let storageBits: Int
    let shift: Int
    let mask: Int
    let floating: Bool
    let black: Double
    let excursion: Double

    init(_ frame: SoftwareVideoFrame, request: BlackDuplicateScanRequest, pixelFormat: String?) throws {
        guard frame.chromaSubsampling != .rgb else { throw PixelBufferError.invalidFormat }
        self.frame = frame
        let plane = frame.planes[0]
        let bounds = CGRect(x: 0, y: 0, width: plane.width, height: plane.height)
        var area = request.analysisRect ?? bounds
        if CGRect(x: 0, y: 0, width: 1, height: 1).contains(area) {
            area = area.applying(.init(scaleX: bounds.width, y: bounds.height))
        }
        area = area.intersection(bounds).integral
        guard !area.isNull, !area.isEmpty else { throw TimelineError.invalidArgument }
        columns = Int(area.minX)..<Int(area.maxX)
        rows = Int(area.minY)..<Int(area.maxY)

        let bits = plane.validBitDepth
        storageBits = plane.bitDepth
        guard bits >= 8, bits <= 16 || bits == 32 else { throw PixelBufferError.invalidFormat }
        shift = plane.bitAlignment == .msb ? storageBits - bits : 0
        mask = (1 << bits) - 1
        floating = bits == 32 || (bits == 16 && (request.usesFloat16Luma || pixelFormat?.contains("f16") == true))
        // Untagged YCbCr uses video range. Float planes carry unit-scale signal values.
        let full = frame.colorProvenance.effective.range == .full
        let scale = floating ? 1.0 / 255 : Double(1 << (bits - 8))
        black = full ? 0 : 16 * scale
        excursion = full ? (floating ? 1 : Double(mask)) : 219 * scale
    }

    func normalized(_ row: UnsafeRawBufferPointer, _ column: Int) throws -> Double {
        let code: Double
        switch storageBits {
        case 8:
            code = Double(row[column])
        case 16:
            let word = row.loadUnaligned(fromByteOffset: column * 2, as: UInt16.self)
            code = floating ? Double(Float16(bitPattern: word)) : Double((Int(word) >> shift) & mask)
        default:
            let word = row.loadUnaligned(fromByteOffset: column * 4, as: UInt32.self)
            code = floating ? Double(Float(bitPattern: word)) : Double((Int(word) >> shift) & mask)
        }
        guard code.isFinite else { throw PixelBufferError.invalidFormat }
        return min(1, max(0, (code - black) / excursion))
    }

    func measure(threshold: Double, reference: ScanLumaPlane?) throws -> LumaMeasurement {
        var result = LumaMeasurement()
        for row in rows {
            try Task.checkCancellation()
            try frame.withRow(plane: 0, row: row) { current in
                if let reference {
                    try reference.frame.withRow(plane: 0, row: row) { previous in
                        for column in columns {
                            let value = try normalized(current, column)
                            let delta = try abs(value - reference.normalized(previous, column))
                            result.add(value, threshold: threshold, delta: delta)
                        }
                    }
                } else {
                    for column in columns {
                        result.add(try normalized(current, column), threshold: threshold, delta: 0)
                    }
                }
            }
        }
        return result
    }
}

private struct LumaMeasurement {
    var samples = 0
    var dark = 0
    var sum = 0.0
    var maximum = 0.0
    var deltaSum = 0.0
    var peak = 0.0
    var mad: Double { deltaSum / Double(samples) }

    mutating func add(_ value: Double, threshold: Double, delta: Double) {
        samples += 1
        if value <= threshold { dark += 1 }
        sum += value
        maximum = max(maximum, value)
        deltaSum += delta
        peak = max(peak, delta)
    }
}

private struct ScanPosition {
    let identity: FrameIdentity
    let index: Int
    let pts: RationalTime
    let end: RationalTime

    func duration(through last: ScanPosition) throws -> RationalTime {
        let base = pts.timebase
        let end = last.end
        guard base.num > 0, base.den > 0, end.timebase.num > 0, end.timebase.den > 0 else {
            throw TimelineError.invalidArgument
        }
        let endTicks = Int128(end.normalizedPTS) * Int128(end.timebase.num) * Int128(base.den)
            / (Int128(base.num) * Int128(end.timebase.den))
        guard let ticks = Int64(exactly: endTicks - Int128(pts.normalizedPTS)), ticks >= 0 else {
            throw TimelineError.invalidArgument
        }
        return RationalTime(rawPTS: ticks, timebase: base)
    }
}

private struct OpenBlackSpan {
    let first: ScanPosition
    var last: ScanPosition
    var count = 0
    var samples = 0
    var sum = 0.0
    var maximum = 0.0

    mutating func include(_ position: ScanPosition, _ measurement: LumaMeasurement) {
        last = position
        count += 1
        samples += measurement.samples
        sum += measurement.sum
        maximum = max(maximum, measurement.maximum)
    }

    func span() throws -> BlackFrameSpan {
        try BlackFrameSpan(
            startFrameIndex: first.index, endFrameIndex: last.index, startPTS: first.pts, endPTS: last.pts,
            frameCount: count, duration: first.duration(through: last),
            meanNormalizedLuma: sum / Double(samples), maxNormalizedLuma: maximum,
            firstFrameIdentity: first.identity, lastFrameIdentity: last.identity)
    }
}

private struct OpenDuplicateRun {
    let reference: ScanPosition
    let digest: Data
    let plane: ScanLumaPlane?
    var last: ScanPosition
    var count = 0
    var exact = true
    var mad = 0.0
    var peak = 0.0

    mutating func include(_ position: ScanPosition, _ measurement: LumaMeasurement, identical: Bool) {
        count += 1
        last = position
        exact = exact && identical
        mad = max(mad, measurement.mad)
        peak = max(peak, measurement.peak)
    }

    func run() throws -> DuplicateFrameRun {
        try DuplicateFrameRun(
            referenceFrameIndex: reference.index, referencePTS: reference.pts, referenceIdentity: reference.identity,
            duplicateStartFrameIndex: reference.index + 1, duplicateEndFrameIndex: last.index,
            duplicateCount: count, duration: reference.duration(through: last), isBitExact: exact,
            maxObservedLumaMAD: mad, maxObservedLumaPeakDelta: peak)
    }
}

// Inputs are consecutive output pictures with resolved color metadata and exclusive display ends.
struct BlackDuplicateAccumulator {
    private let request: BlackDuplicateScanRequest
    private var black: OpenBlackSpan?
    private var duplicate: OpenDuplicateRun?
    private var scanned = 0
    private var blackCount = 0
    private var duplicateCount = 0

    init(_ request: BlackDuplicateScanRequest) throws {
        try request.validate()
        self.request = request
    }

    mutating func append(
        _ frame: SoftwareVideoFrame, end: RationalTime, provenance: ProcessingProvenance? = nil
    ) throws -> BlackDuplicateScanUpdate {
        try Task.checkCancellation()
        let identity = frame.identity
        let position = ScanPosition(
            identity: identity, index: identity.transformedOrdinal ?? identity.presentationIndex ?? scanned,
            pts: identity.transformedInterval?.lowerBound ?? identity.normalizedTimelinePTS, end: end)
        let plane = try ScanLumaPlane(frame, request: request, pixelFormat: provenance?.decode.pixelFormat)
        let reference = duplicate?.plane
        let comparable = reference?.columns == plane.columns && reference?.rows == plane.rows
        let measurement = try plane.measure(threshold: request.blackLumaThreshold, reference: comparable ? reference : nil)
        let digest = frame.allPlaneSHA256()
        try Task.checkCancellation()

        let identical = duplicate?.digest == digest
        let matches: Bool
        let retainPlane: Bool
        switch request.duplicateDetectionMode {
        case .exactChecksum:
            matches = identical
            retainPlane = false
        case let .nearDuplicate(mean, peak):
            matches = comparable && measurement.mad <= mean && measurement.peak <= peak
            retainPlane = true
        }
        var run: DuplicateFrameRun?
        if matches {
            duplicate?.include(position, measurement, identical: identical)
        } else {
            run = try closeDuplicate()
            duplicate = OpenDuplicateRun(reference: position, digest: digest, plane: retainPlane ? plane : nil, last: position)
        }
        var span: BlackFrameSpan?
        if Double(measurement.dark) / Double(measurement.samples) >= request.blackPixelFractionThreshold {
            if black == nil { black = OpenBlackSpan(first: position, last: position) }
            black?.include(position, measurement)
        } else {
            span = try closeBlack()
        }
        scanned += 1
        return update(span, run, provenance: scanned == 1 ? provenance : nil, final: false)
    }

    mutating func finish() throws -> BlackDuplicateScanUpdate {
        try Task.checkCancellation()
        let span = try closeBlack()
        let run = try closeDuplicate()
        return update(span, run, provenance: nil, final: true)
    }

    private mutating func closeBlack() throws -> BlackFrameSpan? {
        defer { black = nil }
        guard let black, black.count >= request.minimumBlackRunFrames else { return nil }
        blackCount += black.count
        return try black.span()
    }

    private mutating func closeDuplicate() throws -> DuplicateFrameRun? {
        defer { duplicate = nil }
        guard let duplicate, duplicate.count >= request.minimumDuplicateCount else { return nil }
        duplicateCount += duplicate.count
        return try duplicate.run()
    }

    private func update(
        _ span: BlackFrameSpan?, _ run: DuplicateFrameRun?, provenance: ProcessingProvenance?, final: Bool
    ) -> BlackDuplicateScanUpdate {
        BlackDuplicateScanUpdate(
            blackSpan: span, duplicateRun: run, totalFramesScanned: scanned, totalBlackFrames: blackCount,
            totalDuplicateFrames: duplicateCount, provenance: provenance, isFinal: final)
    }
}
