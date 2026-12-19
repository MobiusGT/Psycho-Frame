import CoreGraphics
import Foundation

/// A discontinuity between consecutive output pictures.
public struct SceneCutMarker: Sendable {
    /// Identity of the first picture of the new scene.
    public let frameIdentity: FrameIdentity
    /// Normalized output presentation time.
    public let pts: RationalTime
    /// Zero-based output ordinal.
    public let frameIndex: Int
    /// Average of histogram distance and normalized mean absolute luma change, in 0...1.
    public let score: Double
}

/// Compact gradient descriptors for finding visually similar frames.
public struct FrameVisualSignature: Sendable {
    /// Identity of the analyzed picture.
    public let frameIdentity: FrameIdentity
    /// Normalized output presentation time.
    public let pts: RationalTime
    /// Zero-based output ordinal.
    public let frameIndex: Int
    /// Horizontal differences between adjacent cells of a 9 by 8 luma grid.
    public let lumaHash: UInt64
    /// Horizontal differences on the same grid of Sobel magnitudes.
    public let edgeHash: UInt64

    /// Counts differing bits across both hashes, from 0 through 128.
    public func hammingDistance(to other: Self) -> Int {
        (lumaHash ^ other.lumaHash).nonzeroBitCount + (edgeHash ^ other.edgeHash).nonzeroBitCount
    }
}

/// Temporal consensus of non-black content bounds.
public struct ActiveAreaEstimate: Sendable {
    /// Median detected edges in original coded pixels, with a top-left origin.
    public let rect: CGRect
    /// Fraction of all samples agreeing to within one working pixel on every edge.
    public let confidence: Double
    /// Number of frames inspected, including black frames.
    public let sampledFrameCount: Int
}

/// Features accumulated during a single forward decode.
public struct VisualScanResult: Sendable {
    /// Cut candidates in presentation order.
    public let sceneCuts: [SceneCutMarker]
    /// One signature for every output picture.
    public let signatures: [FrameVisualSignature]
    /// Content bounds, or nil when no non-black content was found.
    public let activeArea: ActiveAreaEstimate?
}

extension FrameExtractor {
    /// Analyzes the entire transformed source in one pass, without seeking or building an index.
    /// The working height caps the zscale resolution. Thresholds are normalized to 0...1.
    public func scanVisualFeatures(workingHeight: Int = 480, threshold: Double = 0.25) async throws -> VisualScanResult {
        guard workingHeight >= 8, (0...1).contains(threshold) else { throw TimelineError.invalidArgument }
        let cursor = ExtractionCursor(self)
        return try await admitted {
            do {
                return try await withTaskCancellationHandler {
                    try await cursor.scan(height: workingHeight, threshold: threshold)
                } onCancel: { cursor.interrupt.abort() }
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
    }
}

private extension ExtractionCursor {
    func scan(height: Int, threshold: Double) async throws -> VisualScanResult {
        let scaler = PictureScaler()
        var cuts = [SceneCutMarker]()
        var signatures = [FrameVisualSignature]()
        var areas = [CGRect]()
        var previous: LumaGrid?
        var scale = CGSize.zero
        let config = session.configuration
        while let output = try await nextPicture() {
            let identity = try output.identity(for: config.transform)
            let pts = identity.transformedInterval?.lowerBound ?? output.pts
            let size = output.picture.size
            let rows = min(height, size.height)
            let columns = max(9, Int((Double(size.width * rows) / Double(size.height)).rounded()))
            scale = CGSize(width: Double(size.width) / Double(columns), height: Double(size.height) / Double(rows))
            let options = ZScaleOutputOptions(size: .init(width: columns, height: rows), kernel: .bilinear, pixelFormat: "yuv420p")
            let color = output.info.color(config.defaultColorOverride).effective
            let small = try scaler.convert(output.picture, options: options, tags: color, temporal: config.transform.temporal)
            let grid = try LumaGrid(small, black: color.range == .full ? 8 : 24)
            if let rect = grid.area { areas.append(rect.applying(.init(scaleX: scale.width, y: scale.height))) }
            if let previous, let score = grid.change(from: previous), score > threshold {
                cuts.append(.init(frameIdentity: identity, pts: pts, frameIndex: output.ordinal, score: score))
            }
            signatures.append(.init(frameIdentity: identity, pts: pts, frameIndex: output.ordinal,
                                    lumaHash: grid.lumaHash, edgeHash: grid.edgeHash))
            previous = grid
        }
        try Task.checkCancellation()
        return VisualScanResult(sceneCuts: cuts, signatures: signatures,
                                activeArea: estimate(areas, count: signatures.count, scale: scale))
    }

    func estimate(_ areas: [CGRect], count: Int, scale: CGSize) -> ActiveAreaEstimate? {
        guard !areas.isEmpty else { return nil }
        func median(_ edge: KeyPath<CGRect, CGFloat>) -> CGFloat { areas.map { $0[keyPath: edge] }.sorted()[areas.count / 2] }
        let left = median(\.minX)
        let top = median(\.minY)
        let right = median(\.maxX)
        let bottom = median(\.maxY)
        let agreed = areas.count {
            abs($0.minX - left) <= scale.width && abs($0.maxX - right) <= scale.width
                && abs($0.minY - top) <= scale.height && abs($0.maxY - bottom) <= scale.height
        }
        let rect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        return .init(rect: rect, confidence: Double(agreed) / Double(count), sampledFrameCount: count)
    }
}

private struct LumaGrid {
    let pixels: [UInt8]
    let histogram: [Int]
    let area: CGRect?
    let lumaHash: UInt64
    let edgeHash: UInt64

    init(_ picture: Picture, black: UInt8) throws {
        let width = picture.size.width
        let height = picture.size.height
        let frame = picture.frame.pointee
        guard let data = frame.data.0 else { throw FrameExtractionError.unsupportedFormat(picture.name) }
        var pixels = [UInt8]()
        pixels.reserveCapacity(width * height)
        var bins = [Int](repeating: 0, count: 32)
        var rows = [Int](repeating: 0, count: height)
        var columns = [Int](repeating: 0, count: width)
        var luma = [Int](repeating: 0, count: 72)
        var edge = luma
        var counts = luma
        let pitch = Int(frame.linesize.0)
        for y in 0..<height {
            try Task.checkCancellation()
            let line = data.advanced(by: y * pitch)
            let above = y == 0 ? line : line - pitch
            let below = y + 1 == height ? line : line + pitch
            for x in 0..<width {
                let value = line[x]
                pixels.append(value)
                bins[Int(value >> 3)] += 1
                if value > black {
                    rows[y] += 1
                    columns[x] += 1
                }
                let cell = y * 8 / height * 9 + x * 9 / width
                luma[cell] += Int(value)
                counts[cell] += 1
                let left = max(0, x - 1)
                let right = min(width - 1, x + 1)
                let a = Int(above[right]) - Int(below[left])
                let b = Int(below[right]) - Int(above[left])
                let gx = a + b + 2 * (Int(line[right]) - Int(line[left]))
                let gy = b - a + 2 * (Int(below[x]) - Int(above[x]))
                edge[cell] += abs(gx) + abs(gy)
            }
        }
        self.pixels = pixels
        histogram = bins
        lumaHash = Self.hash(luma, counts)
        edgeHash = Self.hash(edge, counts)
        if let top = rows.firstIndex(where: { $0 > width / 50 }), let bottom = rows.lastIndex(where: { $0 > width / 50 }),
           let left = columns.firstIndex(where: { $0 > height / 50 }), let right = columns.lastIndex(where: { $0 > height / 50 }) {
            area = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        } else { area = nil }
    }

    private static func hash(_ grid: [Int], _ counts: [Int]) -> UInt64 {
        var hash: UInt64 = 0
        for i in 0..<72 where i % 9 != 8 {
            hash <<= 1
            if grid[i] * counts[i + 1] > grid[i + 1] * counts[i] { hash |= 1 }
        }
        return hash
    }

    func change(from other: Self) -> Double? {
        guard pixels.count == other.pixels.count else { return nil }
        var difference = 0
        for i in pixels.indices { difference += abs(Int(pixels[i]) - Int(other.pixels[i])) }
        var distance = 0
        for i in histogram.indices { distance += abs(histogram[i] - other.histogram[i]) }
        return (Double(difference) / 255 + Double(distance) / 2) / (2 * Double(pixels.count))
    }
}
