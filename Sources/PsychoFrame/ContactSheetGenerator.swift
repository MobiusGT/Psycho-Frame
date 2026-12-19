import CoreGraphics
import CoreMedia
import CoreText
import Foundation
import ReelCore

/// Frame selection in presentation order unless explicit targets specify another order.
public enum ContactSheetFrameSelection: Sendable {
    /// Uniform ordinal spacing including both endpoints when possible.
    case evenlySpaced(count: Int)
    /// First frame at or after each interval, omitting repeated selections.
    case interval(seconds: Double)
    /// Frame numbers or normalized presentation timestamps in tile order.
    case explicitTargets([FrameExtractionTarget])
    /// First detected scene transitions in chronological order.
    case sceneCuts(maxCount: Int)
}

/// Geometry in output pixels with an optional summary and per-picture captions.
public struct ContactSheetLayout: Sendable {
    /// Number of tiles across.
    public var columns: Int
    /// Fixed row count, or the minimum required to hold the selection.
    public var rows: Int?
    /// Width of each picture.
    public var tileWidth: Int
    /// Height of each picture, derived from display aspect ratio when omitted.
    public var tileHeight: Int?
    /// Gap between neighboring pictures.
    public var spacing: Int
    /// Outer border on all sides.
    public var margin: Int
    /// Vertical space reserved when the header is enabled.
    public var headerHeight: Int
    /// Straight-alpha background packed as 0xRRGGBBAA.
    public var backgroundRGBA: UInt32
    /// Draw a summary above the grid.
    public var includeHeaderSummary: Bool
    /// Overlay exact timecode, presentation ordinal and PTS on each tile.
    public var stampLabels: Bool

    /// Creates a pixel-aligned grid.
    public init(columns: Int = 4, rows: Int? = nil, tileWidth: Int = 320, tileHeight: Int? = nil,
                spacing: Int = 4, margin: Int = 8, headerHeight: Int = 32, backgroundRGBA: UInt32 = 0x181818FF,
                includeHeaderSummary: Bool = true, stampLabels: Bool = true) {
        self.columns = columns
        self.rows = rows
        self.tileWidth = tileWidth
        self.tileHeight = tileHeight
        self.spacing = spacing
        self.margin = margin
        self.headerHeight = headerHeight
        self.backgroundRGBA = backgroundRGBA
        self.includeHeaderSummary = includeHeaderSummary
        self.stampLabels = stampLabels
    }
}

/// Parameters for an independent SDR contact sheet.
public struct ContactSheetRequest: Sendable {
    /// File or disc selection to index and decode.
    public let source: MediaSource
    /// Pictures to display.
    public var selection: ContactSheetFrameSelection
    /// Grid geometry and caption policy.
    public var layout: ContactSheetLayout
    /// Timecode rate, defaulting to the first indexed frame's cadence.
    public var frameRate: RationalFrameRate?
    /// Use SMPTE drop-frame numbering at compatible rates.
    public var dropFrame: Bool
    /// Timecode origin in frames.
    public var startFrame: Int64
    /// Optional interpretation of source colors.
    public var colorOverride: ColorOverride?
    /// Maximum width or height, subject to an absolute limit of 16,384.
    public var maxCanvasDimension: Int
    /// Maximum RGBA canvas bytes, subject to an absolute limit of 64 MiB.
    public var maxCanvasBytes: Int

    /// Creates a bounded sheet request without opening the source.
    public init(source: MediaSource, selection: ContactSheetFrameSelection, layout: ContactSheetLayout = .init(),
                frameRate: RationalFrameRate? = nil, dropFrame: Bool = false, startFrame: Int64 = 0,
                colorOverride: ColorOverride? = nil, maxCanvasDimension: Int = 16_384, maxCanvasBytes: Int = 64 << 20) {
        self.source = source
        self.selection = selection
        self.layout = layout
        self.frameRate = frameRate
        self.dropFrame = dropFrame
        self.startFrame = startFrame
        self.colorOverride = colorOverride
        self.maxCanvasDimension = maxCanvasDimension
        self.maxCanvasBytes = maxCanvasBytes
    }
}

/// Failures specific to contact sheet planning and rendering.
public enum ContactSheetError: Error, Equatable, Sendable {
    /// The grid exceeds a dimension, allocation or 65,536-tile safety limit.
    case canvasLimitExceeded
    /// Invalid dimensions, counts, interval or insufficient rows.
    case invalidLayout
    /// No video pictures satisfied the selection.
    case emptySelection
    /// The requested numbering cannot represent a selected frame.
    case invalidTimecode
    /// Bitmap allocation or composition failed.
    case renderingFailed
}

/// Exact source and destination of one rendered picture.
public struct ContactSheetTileMetadata: Sendable {
    /// Top-left-origin rectangle in the returned buffer.
    public let rect: CGRect
    /// Identity returned by the off-clock decoder.
    public let frameIdentity: FrameIdentity
    /// SMPTE label for the presentation ordinal.
    public let timecode: Timecode
    /// Normalized presentation timestamp.
    public let pts: RationalTime
    /// Indexed picture type.
    public let pictType: VideoPictureType
    /// Indexed compressed packet length in bytes.
    public let packetSize: Int
}

/// Owned SDR raster, encoded PNG and source evidence in tile order.
public struct ContactSheetResult: Sendable {
    /// Straight-alpha sRGB RGBA8 pixels.
    public let pixelBuffer: HostPixelBufferInput
    /// Complete PNG file.
    public let pngData: Data
    /// Canvas width in pixels.
    public let width: Int
    /// Canvas height in pixels.
    public let height: Int
    /// One metadata record per rendered picture.
    public let tiles: [ContactSheetTileMetadata]
    /// Source and color recipe for the first tile.
    public let provenance: ProcessingProvenance
}

private struct SheetGrid {
    let width: Int
    let height: Int
    let tileHeight: Int
    let layout: ContactSheetLayout
    let header: Int

    init(_ request: ContactSheetRequest, count: Int, automaticHeight: Int) throws {
        layout = request.layout
        tileHeight = layout.tileHeight ?? automaticHeight
        header = layout.includeHeaderSummary ? layout.headerHeight : 0
        let limit = min(request.maxCanvasDimension, 16_384)
        guard count > 0 else { throw ContactSheetError.emptySelection }
        let values = [layout.columns, layout.rows ?? 1, layout.tileWidth, tileHeight]
        let padding = [layout.spacing, layout.margin, header]
        guard values.allSatisfy({ $0 > 0 }), padding.allSatisfy({ $0 >= 0 }) else { throw ContactSheetError.invalidLayout }
        guard count <= 65_536, (values + padding).allSatisfy({ $0 <= limit }) else { throw ContactSheetError.canvasLimitExceeded }
        let required = 1 + (count - 1) / layout.columns
        let rows = layout.rows ?? required
        guard rows >= required else { throw ContactSheetError.invalidLayout }
        width = layout.margin * 2 + layout.columns * layout.tileWidth + (layout.columns - 1) * layout.spacing
        height = layout.margin * 2 + header + rows * tileHeight + (rows - 1) * layout.spacing
        guard width <= limit, height <= limit, width * height * 4 <= min(request.maxCanvasBytes, 64 << 20) else {
            throw ContactSheetError.canvasLimitExceeded
        }
    }

    func rect(_ index: Int) -> CGRect {
        CGRect(x: layout.margin + index % layout.columns * (layout.tileWidth + layout.spacing),
               y: layout.margin + header + index / layout.columns * (tileHeight + layout.spacing),
               width: layout.tileWidth, height: tileHeight)
    }
}

private extension ContactSheetRequest {
    func targets(_ index: VideoPacketIndex, extractor: FrameExtractor) async throws -> [FrameExtractionTarget] {
        guard index.count > 0 else { throw ContactSheetError.emptySelection }
        switch selection {
        case .explicitTargets(let values): return values
        case .evenlySpaced(let count):
            _ = try SheetGrid(self, count: count, automaticHeight: 1)
            return (0..<count).map { number in
                .frameIndex(Int((Double(number) * Double(index.count - 1) / Double(max(1, count - 1))).rounded()))
            }
        case .interval(let seconds):
            guard seconds.isFinite, seconds > 0 else { throw ContactSheetError.invalidLayout }
            var values = [FrameExtractionTarget]()
            var target = 0.0
            for entry in index.entries {
                try Task.checkCancellation()
                let time = index.rationalTime(for: entry).cmTime.seconds
                if time >= target {
                    values.append(.frameIndex(entry.frameIndex))
                    guard values.count <= 65_536 else { throw ContactSheetError.canvasLimitExceeded }
                    target = seconds < time.ulp ? time.nextUp : (floor(time / seconds) + 1) * seconds
                }
            }
            return values
        case .sceneCuts(let count):
            guard count > 0 else { throw ContactSheetError.invalidLayout }
            let scan = try await extractor.scanVisualFeatures()
            return scan.sceneCuts.prefix(min(count, 65_537)).map { .frameIndex($0.frameIndex) }
        }
    }

    func rate(_ index: VideoPacketIndex) throws -> RationalFrameRate {
        if let frameRate { return frameRate }
        guard let first = index.entries.first, first.duration > 0 else { throw ContactSheetError.invalidTimecode }
        var a = Int64(index.timebase.den)
        var b = Int64(index.timebase.num)
        guard a > 0, b > 0, first.duration <= Int64.max / b else { throw ContactSheetError.invalidTimecode }
        b *= first.duration
        var x = a, y = b
        while y != 0 { (x, y) = (y, x % y) }
        a /= x
        b /= x
        guard let numerator = Int32(exactly: a), let denominator = Int32(exactly: b) else {
            throw ContactSheetError.invalidTimecode
        }
        return RationalFrameRate(numerator, denominator)
    }
}

private final class SheetCanvas {
    let grid: SheetGrid
    let context: CGContext

    init(_ grid: SheetGrid) throws {
        self.grid = grid
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: grid.width, height: grid.height, bitsPerComponent: 8,
                                      bytesPerRow: grid.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw ContactSheetError.renderingFailed }
        self.context = context
        let value = grid.layout.backgroundRGBA
        func component(_ shift: Int) -> CGFloat { CGFloat((value >> shift) & 255) / 255 }
        context.setFillColor(red: component(24), green: component(16), blue: component(8), alpha: component(0))
        context.fill(CGRect(x: 0, y: 0, width: grid.width, height: grid.height))
    }

    func caption(_ text: String, in rect: CGRect, overlay: Bool) {
        guard rect.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let band = CGRect(x: rect.minX, y: CGFloat(grid.height) - rect.maxY, width: rect.width,
                          height: min(rect.height, overlay ? 20 : 32))
        context.clip(to: band)
        if overlay {
            context.setFillColor(gray: 0, alpha: 0.76)
            context.fill(band)
        }
        let font = CTFontCreateWithName("Menlo" as CFString, min(overlay ? 12 : 15, band.height * 0.7), nil)
        let string = NSAttributedString(string: text, attributes: [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(string)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let scale = min(1, max(1, band.width - 8) / max(1, width))
        context.textMatrix = CGAffineTransform(scaleX: scale, y: 1)
        context.textPosition = CGPoint(x: band.minX + 4, y: band.midY - (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2)
        CTLineDraw(line, context)
    }

    func draw(_ result: ExtractedFrameResult, tile: ContactSheetTileMetadata) throws -> ProcessingProvenance {
        let source = try ColorSource(frame: result.frame, options: .init(targetPeakNits: 100), extraction: result.provenance)
        let pipe = source.pipeline
        let rect = tile.rect
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { throw ContactSheetError.renderingFailed }
        for y in 0..<Int(rect.height) {
            try Task.checkCancellation()
            let row = bytes.advanced(by: (Int(rect.minY) + y) * context.bytesPerRow + Int(rect.minX) * 4)
            for x in 0..<Int(rect.width) {
                let pixel = try source.pixel(x, y)
                let rgb = pipe.sdrLinear(pipe.linear(pixel.rgb)).bounded.channels(HDRColorMath.srgb)
                for channel in 0..<3 { row[x * 4 + channel] = UInt8(clamping: Int((rgb[channel] * 255).rounded())) }
                row[x * 4 + 3] = 255
            }
        }
        if grid.layout.stampLabels {
            let pts = tile.pts
            let label = "\(tile.timecode)  #\(tile.timecode.frameNumber)  PTS \(pts.normalizedPTS) x \(pts.timebase.num)/\(pts.timebase.den)"
            caption(label, in: rect, overlay: true)
        }
        return source.provenance("CoreGraphics / CoreText, zscale spline36", output: "RGBA8 sRGB", domain: .toneMappedSDR)
    }

    func finish() throws -> (HostPixelBufferInput, Data) {
        guard let bytes = context.data else { throw ContactSheetError.renderingFailed }
        let stride = grid.width * 4
        var data = Data(bytes: bytes, count: stride * grid.height)
        var rows = Data(capacity: data.count + grid.height)
        try data.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
            for y in 0..<grid.height {
                try Task.checkCancellation()
                let start = y * stride
                if grid.layout.backgroundRGBA & 255 != 255 {
                    for i in Swift.stride(from: start, to: start + stride, by: 4) {
                        let alpha = Int(pixels[i + 3])
                        if alpha > 0 && alpha < 255 {
                            for j in i..<(i + 3) { pixels[j] = UInt8(clamping: (Int(pixels[j]) * 255 + alpha / 2) / alpha) }
                        }
                    }
                }
                rows.append(0)
                rows.append(contentsOf: pixels[start..<(start + stride)])
            }
        }
        let buffer = try HostPixelBufferInput(size: .init(width: grid.width, height: grid.height), storage: .rgba8,
                                              data: data, bytesPerRow: stride, alphaMode: .straight,
                                              color: .init(primaries: "bt709", transferFunction: "iec61966-2-1", range: .full))
        var png = PNGCodec.signature
        var header = Data()
        header.pngAppend(UInt32(grid.width))
        header.pngAppend(UInt32(grid.height))
        header.append(contentsOf: [8, 6, 0, 0, 0])
        png.chunk("IHDR", header)
        png.chunk("sRGB", Data([0]))
        try Task.checkCancellation()
        png.chunk("IDAT", try PNGCodec.compress(rows))
        png.chunk("IEND", Data())
        try Task.checkCancellation()
        return (buffer, png)
    }
}

extension PsychoFrameTools {
    /// Indexes and decodes selected pictures off-clock, then composites an SDR PNG and owned raster.
    @concurrent public static func generateContactSheet(_ request: ContactSheetRequest) async throws -> ContactSheetResult {
        try Task.checkCancellation()
        _ = try SheetGrid(request, count: 1, automaticHeight: 1)
        let index = try await VideoPacketIndexer.index(request.source)
        let extractor = FrameExtractor(configuration: .init(source: request.source, packetIndex: index,
                                                            defaultColorOverride: request.colorOverride ?? .init()))
        let targets = try await request.targets(index, extractor: extractor)
        _ = try SheetGrid(request, count: targets.count, automaticHeight: 1)
        let rate = try request.rate(index)
        let layout = request.layout
        var height = layout.tileHeight ?? 1
        if layout.tileHeight == nil {
            guard let first = try await extractor.extractBatch([.init(target: targets[0])]).first?.frame else {
                throw ContactSheetError.emptySelection
            }
            let sar = first.colorProvenance.effective.sampleAspectRatio
            var ratio = 1.0
            if let sar, sar.numerator > 0, sar.denominator > 0 { ratio = Double(sar.numerator) / Double(sar.denominator) }
            let proposed = Double(layout.tileWidth) * Double(first.codedSize.height) / Double(first.codedSize.width) / ratio
            guard let rounded = Int(exactly: proposed.rounded()) else { throw ContactSheetError.canvasLimitExceeded }
            height = max(1, rounded)
        }
        let grid = try SheetGrid(request, count: targets.count, automaticHeight: height)
        let canvas = try SheetCanvas(grid)
        let size = VideoSize(width: layout.tileWidth, height: grid.tileHeight)
        let output = ZScaleOutputOptions(size: size, pixelFormat: "yuv444p16le")
        let requests = targets.map { FrameExtractionRequest(target: $0, output: output) }
        let slots = Dictionary(uniqueKeysWithValues: requests.enumerated().map { ($1.requestID, $0) })
        var tiles = [ContactSheetTileMetadata?](repeating: nil, count: targets.count)
        var provenance: ProcessingProvenance?
        for try await result in extractor.streamBatch(requests) {
            try Task.checkCancellation()
            try autoreleasepool {
                let identity = result.frame.identity
                guard let slot = slots[result.requestID], let ordinal = identity.presentationIndex,
                      let entry = index.entry(atFrameIndex: ordinal) else { throw ContactSheetError.renderingFailed }
                guard let code = Timecode(frameNumber: Int64(ordinal), rate: rate, dropFrame: request.dropFrame,
                                          startFrame: request.startFrame) else { throw ContactSheetError.invalidTimecode }
                let tile = ContactSheetTileMetadata(rect: grid.rect(slot), frameIdentity: identity, timecode: code,
                                                    pts: identity.normalizedTimelinePTS, pictType: entry.pictType, packetSize: Int(entry.byteSize))
                tiles[slot] = tile
                let recipe = try canvas.draw(result, tile: tile)
                if slot == 0 { provenance = recipe }
            }
        }
        try Task.checkCancellation()
        guard let provenance, tiles.allSatisfy({ $0 != nil }) else { throw ContactSheetError.renderingFailed }
        return try autoreleasepool {
            if layout.includeHeaderSummary {
                let title = "\(targets.count) frames   \(rate.numerator)/\(rate.denominator) fps   \(size.width) x \(size.height)"
                canvas.caption(title, in: CGRect(x: layout.margin, y: layout.margin, width: grid.width - 2 * layout.margin,
                                                 height: grid.header), overlay: false)
            }
            let (buffer, png) = try canvas.finish()
            return .init(pixelBuffer: buffer, pngData: png, width: grid.width, height: grid.height,
                         tiles: tiles.compactMap { $0 }, provenance: provenance)
        }
    }

    /// Generates a contact sheet and atomically replaces the destination PNG after successful encoding.
    @concurrent public static func exportContactSheet(_ request: ContactSheetRequest, to url: URL) async throws -> ContactSheetResult {
        let result = try await generateContactSheet(request)
        try Task.checkCancellation()
        try result.pngData.write(to: url, options: .atomic)
        return result
    }
}
