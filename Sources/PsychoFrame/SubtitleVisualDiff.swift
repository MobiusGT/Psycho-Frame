import CoreGraphics
import Foundation

/// Two independent ASS revisions rendered on one canvas.
public struct SubtitleVisualDiffRequest: Sendable {
    /// Reference script.
    public var baseline: ASSScriptSource
    /// Revised script.
    public var candidate: ASSScriptSource
    /// Shared pixel dimensions.
    public var canvasSize: VideoSize
    /// Explicit instants or the union of times from both tracks.
    public var times: ASSSampleTimes
    /// Private reference fonts.
    public var baselineFonts: [ASSFontSource]
    /// Private revision fonts.
    public var candidateFonts: [ASSFontSource]
    /// Emit opaque magenta changed pixels on a transparent canvas in the stream.
    public var includeDiffBuffer: Bool
    /// Host opt-ins, including the required batch inspection capability.
    public var configuration: PsychoFrameConfiguration

    /// Creates a comparison with independent font environments and no video decoder.
    public init(baseline: ASSScriptSource, candidate: ASSScriptSource, canvasSize: VideoSize,
                times: ASSSampleTimes = .transitionsAndMidpoints, baselineFonts: [ASSFontSource] = [],
                candidateFonts: [ASSFontSource] = [], includeDiffBuffer: Bool = false,
                configuration: PsychoFrameConfiguration = .init()) {
        self.baseline = baseline
        self.candidate = candidate
        self.canvasSize = canvasSize
        self.times = times
        self.baselineFonts = baselineFonts
        self.candidateFonts = candidateFonts
        self.includeDiffBuffer = includeDiffBuffer
        self.configuration = configuration
    }
}

/// Visual interpretation of a full composite comparison.
public enum SubtitleVisualChangeKind: Sendable {
    /// Equal premultiplied RGBA pixels.
    case identical
    /// Only previously transparent pixels gained ink.
    case contentAdded
    /// Only previously visible pixels lost ink.
    case contentRemoved
    /// An exact integer translation explains every change.
    case layoutShifted
    /// Ink or styling changed without an independently verified translation.
    case stylingOrGlyphChanged
    /// Equal-sized ink bounds moved and their contents also changed.
    case mixed
}

/// Pixel differences at a single presentation instant.
public struct SubtitleVisualDiffSample: Sendable {
    /// Requested sample time.
    public let time: RationalTime
    /// Overall visual classification.
    public let kind: SubtitleVisualChangeKind
    /// Pixels with any unequal channel.
    public let differingPixelCount: Int
    /// Changed pixels divided by canvas area.
    public let differingPixelFraction: Double
    /// Largest absolute byte difference.
    public let maxChannelDelta: Int
    /// Mean absolute byte difference across all four channels of every canvas pixel.
    public let meanAbsoluteDelta: Double
    /// Tight union of all differences, in top-left canvas coordinates.
    public let changedBounds: CGRect?
    /// Tight bounds of eight-connected changed regions.
    public let changedRegions: [CGRect]
    /// Candidate minus baseline ink origin when the ink extents are comparable.
    public let layoutDelta: CGVector?
    /// Optional RGBA highlight image.
    public let diffBuffer: HostPixelBufferInput?
}

/// Streaming summary that retains no pixel buffers.
public struct SubtitleVisualDiffReport: Sendable {
    /// Total comparisons including identical frames.
    public let sampleCount: Int
    /// Times with at least one differing pixel, in sample order.
    public let differingTimestamps: [RationalTime]
    /// Largest channel change across the entire run.
    public let maxChannelDelta: Int
    /// Mean absolute channel change over all sampled canvases.
    public let meanAbsoluteDelta: Double
    /// Runs of consecutive changed samples separated by identical samples.
    public let changedSpanCount: Int
    /// Ordered script fingerprints and rendering environment.
    public let provenance: ProcessingProvenance
}

extension PsychoFrameTools {
    /// Pulls full-layout visual comparisons under ``PsychoFrameCapability/assBatchInspection``.
    public static func diffASSVisuals(_ request: SubtitleVisualDiffRequest) -> AsyncThrowingStream<SubtitleVisualDiffSample, Error> {
        let cursor = SubtitleDiffCursor(request)
        return assStream { try await cursor.next() }
    }

    /// Compares revisions without retaining images or generating optional stream highlights.
    public static func compareASSVisuals(_ request: SubtitleVisualDiffRequest) async throws -> SubtitleVisualDiffReport {
        var summary = request
        summary.includeDiffBuffer = false
        let cursor = SubtitleDiffCursor(summary)
        var times = [RationalTime]()
        var count = 0
        var peak = 0
        var total = 0.0
        var spans = 0
        var changed = false
        for try await sample in assStream({ try await cursor.next() }) {
            count += 1
            peak = max(peak, sample.maxChannelDelta)
            total += sample.meanAbsoluteDelta
            if sample.kind != .identical {
                if !changed { spans += 1 }
                times.append(sample.time)
            }
            changed = sample.kind != .identical
        }
        try Task.checkCancellation()
        return SubtitleVisualDiffReport(sampleCount: count, differingTimestamps: times, maxChannelDelta: peak,
                                        meanAbsoluteDelta: total / Double(max(1, count)), changedSpanCount: spans,
                                        provenance: try await cursor.provenance())
    }
}

private actor SubtitleDiffCursor {
    let request: SubtitleVisualDiffRequest
    private var pair: (ASSRenderSession, ASSRenderSession)?
    private var record: ProcessingProvenance?
    private var times = [RationalTime]()
    private var index = 0

    init(_ request: SubtitleVisualDiffRequest) { self.request = request }

    func provenance() throws -> ProcessingProvenance {
        guard let record else { throw CancellationError() }
        return record
    }

    func next() throws -> SubtitleVisualDiffSample? {
        do {
            try Task.checkCancellation()
            if record == nil {
                let size = request.canvasSize
                let baseline = try ASSRenderSession(request.baseline, size, request.baselineFonts, request.configuration)
                let candidate = try ASSRenderSession(request.candidate, size, request.candidateFonts, request.configuration)
                times = try request.times.resolve([baseline, candidate])
                record = baseline.provenance(candidate: candidate.fingerprint)
                pair = (baseline, candidate)
            }
            guard let (baseline, candidate) = pair, index < times.count else { pair = nil; return nil }
            let time = times[index]
            index += 1
            return try autoreleasepool {
                let ms = try assMilliseconds(time)
                let left = try baseline.bitmap(ms)
                let right = try candidate.bitmap(ms)
                var comparison = PixelComparison(size: request.canvasSize)
                return try comparison.compare(left, right, time, highlight: request.includeDiffBuffer)
            }
        } catch {
            pair = nil
            throw error
        }
    }
}

// Scan-line connected components. A run may join several components from the preceding row.
private struct ChangedRegions {
    private final class Region {
        var bounds: CGRect
        var parent: Region?
        init(_ bounds: CGRect) { self.bounds = bounds }

        var root: Region {
            var node = self
            while let parent = node.parent { node = parent }
            if node !== self { parent = node }
            return node
        }
    }

    private struct Run {
        let pixels: Range<Int>
        let region: Region
    }

    private var previous = [Run]()
    private var current = [Run]()
    private var regions = [Region]()
    private var first = 0

    mutating func add(_ pixels: Range<Int>, row: Int) {
        let rect = CGRect(x: pixels.lowerBound, y: row, width: pixels.count, height: 1)
        while first < previous.count, previous[first].pixels.upperBound < pixels.lowerBound { first += 1 }
        var match: Region?
        for run in previous[first...] {
            if run.pixels.lowerBound > pixels.upperBound { break }
            let root = run.region.root
            if let match, match !== root {
                match.bounds = match.bounds.union(root.bounds)
                root.parent = match
            } else { match = root }
        }
        let region = match ?? Region(rect)
        if match == nil { regions.append(region) }
        region.bounds = region.bounds.union(rect)
        current.append(Run(pixels: pixels, region: region))
    }

    mutating func finishRow() {
        previous = current
        current = []
        first = 0
    }

    var rectangles: [CGRect] { regions.compactMap { $0.parent == nil ? $0.bounds : nil } }
}

private struct PixelComparison {
    let size: VideoSize
    var before = CGRect.null
    var after = CGRect.null
    var regions = ChangedRegions()
    var count = 0
    var peak = 0
    var sum = 0
    var onlyAdded = true
    var onlyRemoved = true

    mutating func compare(_ left: Data, _ right: Data, _ time: RationalTime, highlight: Bool) throws -> SubtitleVisualDiffSample {
        var buffer = Data(count: highlight ? left.count : 0)
        if left != right {
            try left.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
                try right.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                    try buffer.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                        try scan(a, b, output)
                    }
                }
            }
        }
        let rects = regions.rectangles
        let bounds = rects.reduce(CGRect.null) { $0.union($1) }
        let (kind, delta) = try classify(left, right)
        let image = try highlight ? HostPixelBufferInput(size: size, storage: .rgba8, data: buffer,
                                                        bytesPerRow: size.width * 4, alphaMode: .premultiplied, color: .init()) : nil
        return .init(time: time, kind: kind, differingPixelCount: count,
                     differingPixelFraction: Double(count) / Double(size.width * size.height),
                     maxChannelDelta: peak, meanAbsoluteDelta: Double(sum) / Double(left.count),
                     changedBounds: bounds.isNull ? nil : bounds, changedRegions: rects, layoutDelta: delta, diffBuffer: image)
    }

    mutating func scan(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer, _ output: UnsafeMutableRawBufferPointer) throws {
        for y in 0..<size.height {
            try Task.checkCancellation()
            var start: Int?
            for x in 0..<size.width {
                let offset = (y * size.width + x) * 4
                if a[offset + 3] > 0 { before = before.union(CGRect(x: x, y: y, width: 1, height: 1)) }
                if b[offset + 3] > 0 { after = after.union(CGRect(x: x, y: y, width: 1, height: 1)) }
                if a.loadUnaligned(fromByteOffset: offset, as: UInt32.self) == b.loadUnaligned(fromByteOffset: offset, as: UInt32.self) {
                    if let lower = start { regions.add(lower..<x, row: y); start = nil }
                    continue
                }
                if start == nil { start = x }
                count += 1
                if a[offset + 3] > 0 { onlyAdded = false }
                if b[offset + 3] > 0 { onlyRemoved = false }
                for channel in offset..<(offset + 4) {
                    let delta = abs(Int(a[channel]) - Int(b[channel]))
                    peak = max(peak, delta)
                    sum += delta
                }
                if !output.isEmpty {
                    output[offset] = 255
                    output[offset + 2] = 255
                    output[offset + 3] = 255
                }
            }
            if let start { regions.add(start..<size.width, row: y) }
            regions.finishRow()
        }
    }

    func classify(_ left: Data, _ right: Data) throws -> (SubtitleVisualChangeKind, CGVector?) {
        if count == 0 { return (.identical, nil) }
        if onlyAdded { return (.contentAdded, nil) }
        if onlyRemoved { return (.contentRemoved, nil) }
        guard before.size == after.size, before.origin != after.origin else { return (.stylingOrGlyphChanged, nil) }
        let shift = CGVector(dx: after.minX - before.minX, dy: after.minY - before.minY)
        for row in 0..<Int(before.height) {
            try Task.checkCancellation()
            let a = ((Int(before.minY) + row) * size.width + Int(before.minX)) * 4
            let b = ((Int(after.minY) + row) * size.width + Int(after.minX)) * 4
            let width = Int(before.width) * 4
            if left[a..<(a + width)] != right[b..<(b + width)] { return (.mixed, shift) }
        }
        return (.layoutShifted, shift)
    }
}
