import CoreGraphics
import CReelDeps
import Foundation
import ReelCore

extension RationalTime {
    /// Creates a normalized time from a tick numerator `value` and denominator `timescale` (`value / timescale` seconds).
    public init(value: Int64, timescale: Int32) {
        self.init(rawPTS: value, timebase: Rational(1, timescale))
    }

    /// Numerator in ``timescale`` ticks.
    public var value: Int64 {
        if timebase.num == 1 { return normalizedPTS }
        let product = Int128(normalizedPTS) * Int128(timebase.num)
        if let exact = Int64(exactly: product) { return exact }
        return cmTime.value
    }

    /// Denominator tick scale.
    public var timescale: Int32 {
        if timebase.num == 1 { return timebase.den }
        let product = Int128(normalizedPTS) * Int128(timebase.num)
        if Int64(exactly: product) != nil { return timebase.den }
        return cmTime.timescale
    }
}

/// Output pixel storage format for rasterized transparent ASS subtitle bitmaps.
public enum ASSBitmapPixelFormat: String, Sendable, Hashable, Codable {
    /// Premultiplied 8-bit RGBA (`R, G, B <= A`), matching ``BitmapSubtitleCue`` output.
    case premultipliedRGBA8
    /// Straight (un-premultiplied) 8-bit RGBA quantized directly from `Float32` compositing.
    case straightRGBA8
}

/// Settings for an off-clock, pull-based transparent ASS RGBA rasterization stream.
public struct ASSBitmapRasterizationRequest: Sendable {
    /// Input ASS subtitle script.
    public var script: ASSScriptSource
    /// Target subtitle canvas dimensions in pixels (capped at `3840x2160`).
    public var canvasSize: VideoSize
    /// Session-private fonts attached to `libass`.
    public var fonts: [ASSFontSource]
    /// Sample instants or span schedule on the normalized subtitle timeline.
    public var times: ASSSampleTimes
    /// When `true`, crops each non-empty frame to its tightest integer-aligned non-transparent bounds.
    public var cropToTightBounds: Bool
    /// Output RGBA byte layout (defaults to `.premultipliedRGBA8`).
    public var pixelFormat: ASSBitmapPixelFormat
    /// Whether `libass` may resolve missing faces through macOS CoreText system fonts.
    public var allowSystemFontFallback: Bool
    /// Host opt-ins; must enable ``PsychoFrameCapability/assBatchInspection``.
    public var configuration: PsychoFrameConfiguration?

    /// Creates a rasterization request without opening files or allocating native `libass` handles.
    public init(
        script: ASSScriptSource,
        canvasSize: VideoSize,
        fonts: [ASSFontSource] = [],
        times: ASSSampleTimes,
        cropToTightBounds: Bool = true,
        pixelFormat: ASSBitmapPixelFormat = .premultipliedRGBA8,
        allowSystemFontFallback: Bool = true,
        configuration: PsychoFrameConfiguration? = nil
    ) {
        self.script = script
        self.canvasSize = canvasSize
        self.fonts = fonts
        self.times = times
        self.cropToTightBounds = cropToTightBounds
        self.pixelFormat = pixelFormat
        self.allowSystemFontFallback = allowSystemFontFallback
        self.configuration = configuration
    }
}

/// One transparent RGBA subtitle bitmap frame or clear-screen epoch emitted by ``PsychoFrameTools/rasterizeASSBitmaps(_:)``.
public struct ASSRasterizedBitmapFrame: Sendable, Equatable {
    /// Inclusive presentation timestamp in seconds.
    public let timestamp: Double
    /// Exclusive end timestamp in seconds for span modes, or `nil` for point samples and trailing clear-screen epochs.
    public let endTimestamp: Double?
    /// Exact rational start timestamp.
    public let startTime: RationalTime
    /// Exact rational exclusive end timestamp for span modes, or `nil` when unbounded.
    public let endTime: RationalTime?
    /// Full subtitle canvas dimensions in pixels.
    public let canvasSize: VideoSize
    /// Integer-aligned tight bounds (when cropped) or full canvas rect (when uncropped and non-empty); always `.zero` when ``isEmpty``.
    public let placementRect: CGRect
    /// Disjoint, integer-aligned, canvas-clipped active subtitle clusters merged within 2 pixels; always `[]` when ``isEmpty``.
    public let activeRegions: [CGRect]
    /// Width of ``rgbaData`` in pixels (`0` when ``isEmpty``).
    public let width: Int
    /// Height of ``rgbaData`` in pixels (`0` when ``isEmpty``).
    public let height: Int
    /// Bytes per row in ``rgbaData`` (`width * 4`, or `0` when ``isEmpty``).
    public let bytesPerRow: Int
    /// `true` on blank timestamps, inter-event gaps, and trailing clear-screen epochs.
    public let isEmpty: Bool
    /// Pixel format of ``rgbaData``.
    public let pixelFormat: ASSBitmapPixelFormat
    /// Tightly packed `height * bytesPerRow` RGBA bytes in ``pixelFormat``, or empty `Data()` when ``isEmpty``.
    public let rgbaData: Data

    /// Creates a rasterized subtitle bitmap frame value.
    public init(
        timestamp: Double,
        endTimestamp: Double?,
        startTime: RationalTime,
        endTime: RationalTime?,
        canvasSize: VideoSize,
        placementRect: CGRect,
        activeRegions: [CGRect],
        width: Int,
        height: Int,
        bytesPerRow: Int,
        isEmpty: Bool,
        pixelFormat: ASSBitmapPixelFormat,
        rgbaData: Data
    ) {
        self.timestamp = timestamp
        self.endTimestamp = endTimestamp
        self.startTime = startTime
        self.endTime = endTime
        self.canvasSize = canvasSize
        self.placementRect = placementRect
        self.activeRegions = activeRegions
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.isEmpty = isEmpty
        self.pixelFormat = pixelFormat
        self.rgbaData = rgbaData
    }

    static func empty(
        startTime: RationalTime,
        endTime: RationalTime?,
        canvasSize: VideoSize,
        pixelFormat: ASSBitmapPixelFormat
    ) -> ASSRasterizedBitmapFrame {
        ASSRasterizedBitmapFrame(
            timestamp: secondsOf(startTime),
            endTimestamp: endTime.map(secondsOf),
            startTime: startTime,
            endTime: endTime,
            canvasSize: canvasSize,
            placementRect: .zero,
            activeRegions: [],
            width: 0,
            height: 0,
            bytesPerRow: 0,
            isEmpty: true,
            pixelFormat: pixelFormat,
            rgbaData: Data()
        )
    }

    func closing(at newEndTime: RationalTime?) -> ASSRasterizedBitmapFrame {
        ASSRasterizedBitmapFrame(
            timestamp: timestamp,
            endTimestamp: newEndTime.map(secondsOf),
            startTime: startTime,
            endTime: newEndTime,
            canvasSize: canvasSize,
            placementRect: placementRect,
            activeRegions: activeRegions,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            isEmpty: isEmpty,
            pixelFormat: pixelFormat,
            rgbaData: rgbaData
        )
    }

    func hasIdenticalContent(to other: ASSRasterizedBitmapFrame) -> Bool {
        isEmpty == other.isEmpty
            && placementRect == other.placementRect
            && activeRegions == other.activeRegions
            && width == other.width
            && height == other.height
            && bytesPerRow == other.bytesPerRow
            && pixelFormat == other.pixelFormat
            && rgbaData == other.rgbaData
    }
}

extension PsychoFrameTools {
    /// Pull-based, off-clock transparent ASS RGBA rasterizer. Requires ``PsychoFrameCapability/assBatchInspection``.
    public static func rasterizeASSBitmaps(
        _ request: ASSBitmapRasterizationRequest
    ) -> AsyncThrowingStream<ASSRasterizedBitmapFrame, Error> {
        let cursor = ASSBitmapRasterizationCursor(request)
        return assStream { try await cursor.next() }
    }
}

private func secondsOf(_ time: RationalTime) -> Double {
    let cm = time.cmTime
    if cm.isNumeric { return cm.seconds }
    guard time.timebase.den != 0 else { return 0 }
    return Double(time.normalizedPTS) * Double(time.timebase.num) / Double(time.timebase.den)
}

private actor ASSBitmapRasterizationCursor {
    private static let maxCanvasWidth = 3_840
    private static let maxCanvasHeight = 2_160
    private static let maxCanvasPixels = maxCanvasWidth * maxCanvasHeight

    private enum Mode {
        case points([RationalTime], Int)
        case eventSpans([RationalTime], Int)
        case renderedSpans(RenderedSpanStepper)
    }

    private let request: ASSBitmapRasterizationRequest
    private var session: ASSRenderSession?
    private var mode: Mode?
    private var prepared = false
    private var pulling = false

    init(_ request: ASSBitmapRasterizationRequest) {
        self.request = request
    }

    private func prepare() throws {
        try Task.checkCancellation()
        let configuration = request.configuration ?? .default
        guard configuration.isEnabled(.assBatchInspection) else {
            throw ASSInspectionError.capabilityDisabled(.assBatchInspection)
        }
        try ASSRenderSession.validate(
            request.canvasSize,
            maxWidth: Self.maxCanvasWidth,
            maxHeight: Self.maxCanvasHeight,
            maxPixels: Self.maxCanvasPixels
        )
        if case .distinctRenderedSpans(let frameRate) = request.times {
            _ = try ASSSampleTimes.validateFrameRate(frameRate)
        }

        let renderer = try ASSRenderSession(
            request.script,
            request.canvasSize,
            request.fonts,
            configuration,
            allowSystemFontFallback: request.allowSystemFontFallback,
            maxWidth: Self.maxCanvasWidth,
            maxHeight: Self.maxCanvasHeight,
            maxPixels: Self.maxCanvasPixels
        )
        session = renderer

        switch request.times {
        case .timestamps, .seconds, .midpoints, .transitionsAndMidpoints:
            let times = try request.times.resolve([renderer])
            mode = .points(times, 0)
        case .distinctEventSpans:
            let boundaries = try ASSSampleTimes.eventBoundaries([renderer])
            mode = .eventSpans(boundaries, 0)
        case .distinctRenderedSpans(let frameRate):
            let (fpsNum, fpsDen) = try ASSSampleTimes.validateFrameRate(frameRate)
            let ranges = try ASSSampleTimes.activeFrameRanges([renderer], fpsNum: fpsNum, fpsDen: fpsDen)
            mode = .renderedSpans(RenderedSpanStepper(fpsNum: fpsNum, fpsDen: fpsDen, ranges: ranges))
        }
        prepared = true
    }

    func next() throws -> ASSRasterizedBitmapFrame? {
        guard !pulling else { throw TimelineError.invalidArgument }
        pulling = true
        defer { pulling = false }
        do {
            try Task.checkCancellation()
            if !prepared { try prepare() }
            guard let session, let currentMode = mode else { return nil }

            switch currentMode {
            case .points(let times, let index):
                guard index < times.count else {
                    cleanup()
                    return nil
                }
                let time = times[index]
                mode = .points(times, index + 1)
                let ms = try assMilliseconds(time)
                return try autoreleasepool {
                    let (images, _) = try session.renderImagesWithChange(at: ms)
                    return try ASSBitmapCompositor.rasterize(
                        images: images,
                        canvasSize: session.size,
                        startTime: time,
                        endTime: nil,
                        cropToTightBounds: request.cropToTightBounds,
                        pixelFormat: request.pixelFormat
                    )
                }

            case .eventSpans(let boundaries, let index):
                guard index < boundaries.count else {
                    cleanup()
                    return nil
                }
                let startTime = boundaries[index]
                let endTime: RationalTime? = (index + 1 < boundaries.count) ? boundaries[index + 1] : nil
                mode = .eventSpans(boundaries, index + 1)
                let ms = try assMilliseconds(startTime)
                return try autoreleasepool {
                    let (images, _) = try session.renderImagesWithChange(at: ms)
                    return try ASSBitmapCompositor.rasterize(
                        images: images,
                        canvasSize: session.size,
                        startTime: startTime,
                        endTime: endTime,
                        cropToTightBounds: request.cropToTightBounds,
                        pixelFormat: request.pixelFormat
                    )
                }

            case .renderedSpans(var stepper):
                let emitted = try stepper.step(
                    session: session,
                    cropToTightBounds: request.cropToTightBounds,
                    pixelFormat: request.pixelFormat
                )
                if emitted == nil {
                    cleanup()
                } else {
                    mode = .renderedSpans(stepper)
                }
                return emitted
            }
        } catch {
            cleanup()
            try Task.checkCancellation()
            throw error
        }
    }

    private func cleanup() {
        session = nil
        mode = nil
    }
}

private struct RenderedSpanStepper {
    let fpsNum: Int32
    let fpsDen: Int64
    let ranges: [Range<Int64>]
    var rangeIndex = 0
    var frameIndex: Int64
    var hasPreviousRender = false
    var pending: ASSRasterizedBitmapFrame?
    var finished = false

    init(fpsNum: Int32, fpsDen: Int64, ranges: [Range<Int64>]) {
        self.fpsNum = fpsNum
        self.fpsDen = fpsDen
        self.ranges = ranges
        self.frameIndex = ranges.first?.lowerBound ?? 0
    }

    mutating func step(
        session: ASSRenderSession,
        cropToTightBounds: Bool,
        pixelFormat: ASSBitmapPixelFormat
    ) throws -> ASSRasterizedBitmapFrame? {
        if finished { return nil }
        guard !ranges.isEmpty else {
            finished = true
            return nil
        }

        while true {
            try Task.checkCancellation()

            if rangeIndex >= ranges.count {
                finished = true
                defer { pending = nil }
                return pending?.closing(at: nil)
            }

            if frameIndex >= ranges[rangeIndex].upperBound {
                let clearTime = try ASSSampleTimes.frameGridTime(
                    ranges[rangeIndex].upperBound,
                    fpsNum: fpsNum,
                    fpsDen: fpsDen
                )
                rangeIndex += 1
                if rangeIndex < ranges.count {
                    frameIndex = ranges[rangeIndex].lowerBound
                    hasPreviousRender = false
                    if let current = pending {
                        if current.isEmpty { continue }
                        let emitted = current.closing(at: clearTime)
                        pending = ASSRasterizedBitmapFrame.empty(
                            startTime: clearTime,
                            endTime: nil,
                            canvasSize: session.size,
                            pixelFormat: pixelFormat
                        )
                        return emitted
                    } else {
                        pending = ASSRasterizedBitmapFrame.empty(
                            startTime: clearTime,
                            endTime: nil,
                            canvasSize: session.size,
                            pixelFormat: pixelFormat
                        )
                        continue
                    }
                } else {
                    if let current = pending {
                        if current.isEmpty {
                            finished = true
                            pending = nil
                            return current.closing(at: nil)
                        }
                        let emitted = current.closing(at: clearTime)
                        pending = ASSRasterizedBitmapFrame.empty(
                            startTime: clearTime,
                            endTime: nil,
                            canvasSize: session.size,
                            pixelFormat: pixelFormat
                        )
                        return emitted
                    } else {
                        finished = true
                        return nil
                    }
                }
            }

            let currentFrameIndex = frameIndex
            frameIndex += 1
            let currentTime = try ASSSampleTimes.frameGridTime(
                currentFrameIndex,
                fpsNum: fpsNum,
                fpsDen: fpsDen
            )
            let ms = try ASSSampleTimes.frameGridMillisecondsFloor(
                currentFrameIndex,
                fpsNum: fpsNum,
                fpsDen: fpsDen
            )

            let candidate: ASSRasterizedBitmapFrame? = try autoreleasepool {
                let (images, detectChange) = try session.renderImagesWithChange(at: ms)
                let unchanged = hasPreviousRender && detectChange == 0
                hasPreviousRender = true
                if unchanged { return nil }
                return try ASSBitmapCompositor.rasterize(
                    images: images,
                    canvasSize: session.size,
                    startTime: currentTime,
                    endTime: nil,
                    cropToTightBounds: cropToTightBounds,
                    pixelFormat: pixelFormat
                )
            }

            guard let candidate else { continue }

            if let current = pending {
                if current.hasIdenticalContent(to: candidate) { continue }
                let emitted = current.closing(at: currentTime)
                pending = candidate
                return emitted
            } else {
                pending = candidate
            }
        }
    }
}

private enum ASSBitmapCompositor {
    private struct PixelRect {
        var minX: Int
        var minY: Int
        var maxX: Int
        var maxY: Int

        var width: Int { maxX - minX }
        var height: Int { maxY - minY }
        var cgRect: CGRect { CGRect(x: minX, y: minY, width: width, height: height) }

        func isNearOrIntersecting(_ other: PixelRect, margin: Int) -> Bool {
            minX <= other.maxX + margin
                && other.minX <= maxX + margin
                && minY <= other.maxY + margin
                && other.minY <= maxY + margin
        }

        func union(_ other: PixelRect) -> PixelRect {
            PixelRect(
                minX: min(minX, other.minX),
                minY: min(minY, other.minY),
                maxX: max(maxX, other.maxX),
                maxY: max(maxY, other.maxY)
            )
        }
    }

    private struct ClippedNode {
        let image: ASS_Image
        let clipped: PixelRect
        let tightInk: PixelRect
    }

    static func rasterize(
        images: [ASS_Image],
        canvasSize: VideoSize,
        startTime: RationalTime,
        endTime: RationalTime?,
        cropToTightBounds: Bool,
        pixelFormat: ASSBitmapPixelFormat
    ) throws -> ASSRasterizedBitmapFrame {
        try Task.checkCancellation()
        guard !images.isEmpty else {
            return .empty(startTime: startTime, endTime: endTime, canvasSize: canvasSize, pixelFormat: pixelFormat)
        }

        var clippedNodes = [ClippedNode]()
        clippedNodes.reserveCapacity(images.count)
        var unionRect: PixelRect?

        for image in images {
            try Task.checkCancellation()
            guard image.w > 0, image.h > 0, (image.color & 0xFF) != 255, let bitmap = image.bitmap else {
                continue
            }
            let x0 = max(0, Int(image.dst_x))
            let y0 = max(0, Int(image.dst_y))
            let x1 = min(canvasSize.width, Int(image.dst_x) + Int(image.w))
            let y1 = min(canvasSize.height, Int(image.dst_y) + Int(image.h))
            guard x1 > x0, y1 > y0 else { continue }

            let srcX0 = x0 - Int(image.dst_x)
            let srcY0 = y0 - Int(image.dst_y)
            let spanW = x1 - x0
            let spanH = y1 - y0
            let stride = Int(image.stride)

            var inkMinX = Int.max
            var inkMinY = Int.max
            var inkMaxX = Int.min
            var inkMaxY = Int.min

            for row in 0..<spanH {
                if row.isMultiple(of: 64) { try Task.checkCancellation() }
                let line = bitmap.advanced(by: (srcY0 + row) * stride + srcX0)
                for col in 0..<spanW where line[col] != 0 {
                    let gx = x0 + col
                    let gy = y0 + row
                    if gx < inkMinX { inkMinX = gx }
                    if gy < inkMinY { inkMinY = gy }
                    if gx + 1 > inkMaxX { inkMaxX = gx + 1 }
                    if gy + 1 > inkMaxY { inkMaxY = gy + 1 }
                }
            }
            guard inkMinX < inkMaxX, inkMinY < inkMaxY else { continue }

            let tight = PixelRect(minX: inkMinX, minY: inkMinY, maxX: inkMaxX, maxY: inkMaxY)
            clippedNodes.append(
                ClippedNode(
                    image: image,
                    clipped: PixelRect(minX: x0, minY: y0, maxX: x1, maxY: y1),
                    tightInk: tight
                )
            )
            unionRect = unionRect.map { $0.union(tight) } ?? tight
        }

        guard let bounds = unionRect else {
            return .empty(startTime: startTime, endTime: endTime, canvasSize: canvasSize, pixelFormat: pixelFormat)
        }

        let bufW = bounds.width
        let bufH = bounds.height
        var accum = [Float](repeating: 0, count: bufW * bufH * 4)

        try accum.withUnsafeMutableBufferPointer { dst in
            for node in clippedNodes {
                try Task.checkCancellation()
                guard let bitmap = node.image.bitmap else { continue }
                let color = node.image.color
                let red = Float((color >> 24) & 0xFF) / 255.0
                let green = Float((color >> 16) & 0xFF) / 255.0
                let blue = Float((color >> 8) & 0xFF) / 255.0
                // libass stores inverted transparency in the low byte: 0 = opaque, 255 = transparent.
                let colorAlpha = Float(255 - (color & 0xFF)) / 255.0
                let alphaScale = colorAlpha / 255.0

                let rect = node.tightInk
                let srcX0 = rect.minX - Int(node.image.dst_x)
                let srcY0 = rect.minY - Int(node.image.dst_y)
                let dstX0 = rect.minX - bounds.minX
                let dstY0 = rect.minY - bounds.minY
                let spanW = rect.width
                let spanH = rect.height
                let stride = Int(node.image.stride)

                for row in 0..<spanH {
                    if row.isMultiple(of: 64) { try Task.checkCancellation() }
                    let srcLine = bitmap.advanced(by: (srcY0 + row) * stride + srcX0)
                    let dstRowOffset = ((dstY0 + row) * bufW + dstX0) * 4
                    for col in 0..<spanW {
                        let mask = srcLine[col]
                        if mask == 0 { continue }
                        let srcA = Float(mask) * alphaScale
                        let invA = 1.0 - srcA
                        let offset = dstRowOffset + col * 4
                        dst[offset] = red * srcA + dst[offset] * invA
                        dst[offset + 1] = green * srcA + dst[offset + 1] * invA
                        dst[offset + 2] = blue * srcA + dst[offset + 2] * invA
                        dst[offset + 3] = srcA + dst[offset + 3] * invA
                    }
                }
            }
        }

        // Find tightest quantized non-transparent bounds in canvas coordinates.
        var outMinX = Int.max
        var outMinY = Int.max
        var outMaxX = Int.min
        var outMaxY = Int.min

        try accum.withUnsafeBufferPointer { src in
            for row in 0..<bufH {
                if row.isMultiple(of: 64) { try Task.checkCancellation() }
                let rowOffset = row * bufW * 4
                for col in 0..<bufW {
                    let alpha = src[rowOffset + col * 4 + 3]
                    if quantizeUnit(alpha) > 0 {
                        let gx = bounds.minX + col
                        let gy = bounds.minY + row
                        if gx < outMinX { outMinX = gx }
                        if gy < outMinY { outMinY = gy }
                        if gx + 1 > outMaxX { outMaxX = gx + 1 }
                        if gy + 1 > outMaxY { outMaxY = gy + 1 }
                    }
                }
            }
        }

        guard outMinX < outMaxX, outMinY < outMaxY else {
            return .empty(startTime: startTime, endTime: endTime, canvasSize: canvasSize, pixelFormat: pixelFormat)
        }

        let outputRect: PixelRect
        if cropToTightBounds {
            outputRect = PixelRect(minX: outMinX, minY: outMinY, maxX: outMaxX, maxY: outMaxY)
        } else {
            outputRect = PixelRect(minX: 0, minY: 0, maxX: canvasSize.width, maxY: canvasSize.height)
        }

        let outW = outputRect.width
        let outH = outputRect.height
        let bytesPerRow = outW * 4
        var rgbaData = Data(count: outH * bytesPerRow)

        let copyMinX = max(outputRect.minX, bounds.minX)
        let copyMinY = max(outputRect.minY, bounds.minY)
        let copyMaxX = min(outputRect.maxX, bounds.maxX)
        let copyMaxY = min(outputRect.maxY, bounds.maxY)

        try accum.withUnsafeBufferPointer { src in
            try rgbaData.withUnsafeMutableBytes { rawDst in
                guard let dst = rawDst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for gy in copyMinY..<copyMaxY {
                    if (gy - copyMinY).isMultiple(of: 64) { try Task.checkCancellation() }
                    let srcRowOffset = (gy - bounds.minY) * bufW * 4
                    let dstRowOffset = (gy - outputRect.minY) * bytesPerRow
                    for gx in copyMinX..<copyMaxX {
                        let srcOffset = srcRowOffset + (gx - bounds.minX) * 4
                        let a = src[srcOffset + 3]
                        let outA = quantizeUnit(a)
                        if outA == 0 { continue }

                        let dstOffset = dstRowOffset + (gx - outputRect.minX) * 4
                        let r = src[srcOffset]
                        let g = src[srcOffset + 1]
                        let b = src[srcOffset + 2]

                        switch pixelFormat {
                        case .premultipliedRGBA8:
                            dst[dstOffset] = min(quantizeUnit(r), outA)
                            dst[dstOffset + 1] = min(quantizeUnit(g), outA)
                            dst[dstOffset + 2] = min(quantizeUnit(b), outA)
                            dst[dstOffset + 3] = outA
                        case .straightRGBA8:
                            let invA = a > 0 ? (1.0 / a) : 0
                            dst[dstOffset] = quantizeUnit(r * invA)
                            dst[dstOffset + 1] = quantizeUnit(g * invA)
                            dst[dstOffset + 2] = quantizeUnit(b * invA)
                            dst[dstOffset + 3] = outA
                        }
                    }
                }
            }
        }

        let activeRegions = mergeRegions(clippedNodes.map(\.tightInk), margin: 2)
        return ASSRasterizedBitmapFrame(
            timestamp: secondsOf(startTime),
            endTimestamp: endTime.map(secondsOf),
            startTime: startTime,
            endTime: endTime,
            canvasSize: canvasSize,
            placementRect: outputRect.cgRect,
            activeRegions: activeRegions,
            width: outW,
            height: outH,
            bytesPerRow: bytesPerRow,
            isEmpty: false,
            pixelFormat: pixelFormat,
            rgbaData: rgbaData
        )
    }

    @inline(__always)
    private static func quantizeUnit(_ value: Float) -> UInt8 {
        if value <= 0 { return 0 }
        if value >= 1 { return 255 }
        return UInt8((value * 255.0).rounded())
    }

    private static func mergeRegions(_ rects: [PixelRect], margin: Int) -> [CGRect] {
        var clusters = rects
        var changed = true
        while changed {
            changed = false
            var i = 0
            while i < clusters.count {
                var j = i + 1
                while j < clusters.count {
                    if clusters[i].isNearOrIntersecting(clusters[j], margin: margin) {
                        clusters[i] = clusters[i].union(clusters[j])
                        clusters.remove(at: j)
                        changed = true
                    } else {
                        j += 1
                    }
                }
                i += 1
            }
        }
        return clusters
            .sorted { ($0.minY, $0.minX, $0.width, $0.height) < ($1.minY, $1.minX, $1.width, $1.height) }
            .map(\.cgRect)
    }
}
