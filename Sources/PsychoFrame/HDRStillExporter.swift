import ReelCore
import CoreGraphics
import Foundation
import simd
import zlib

/// PNG coding-independent code points for full or limited range RGB.
public struct PNGColorInformation: Sendable, Hashable, Codable {
    /// H.273 primary index.
    public let primaries: UInt8
    /// H.273 transfer characteristic.
    public let transfer: UInt8
    /// Identity matrix, required for PNG RGB.
    public var matrixCoefficients: UInt8 { 0 }
    /// One for full range and zero for video range.
    public let fullRange: UInt8

    var bytes: Data { Data([primaries, transfer, matrixCoefficients, fullRange]) }
}

/// SMPTE ST 2086 color volume with CIE xy coordinates and absolute luminance.
public struct MasteringDisplayVolume: Sendable, Hashable, Codable {
    /// Red primary.
    public let red: CGPoint
    /// Green primary.
    public let green: CGPoint
    /// Blue primary.
    public let blue: CGPoint
    /// Reference white.
    public let whitePoint: CGPoint
    /// Brightest white in cd/m².
    public let maxLuminance: Double
    /// Darkest black in cd/m².
    public let minLuminance: Double

    /// Specifies the mastering monitor, defaulting to BT.2020 primaries and D65 white.
    public init(red: CGPoint = .init(x: 0.708, y: 0.292), green: CGPoint = .init(x: 0.170, y: 0.797),
                blue: CGPoint = .init(x: 0.131, y: 0.046), whitePoint: CGPoint = .init(x: 0.3127, y: 0.329),
                maxLuminance: Double, minLuminance: Double = 0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.whitePoint = whitePoint
        self.maxLuminance = maxLuminance
        self.minLuminance = minLuminance
    }

    func bytes() throws -> Data {
        var data = Data()
        for point in [red, green, blue, whitePoint] {
            for coordinate in [point.x, point.y] {
                guard (0...1).contains(coordinate) else { throw PixelBufferError.invalidFormat }
                data.pngAppend(UInt16((coordinate * 50_000).rounded()))
            }
        }
        guard maxLuminance >= minLuminance else { throw PixelBufferError.invalidLuminance }
        try data.pngNits(maxLuminance)
        try data.pngNits(minLuminance)
        return data
    }
}

/// Content light levels in cd/m² with PNG fractional precision.
public struct ContentLightLevelInfo: Sendable, Hashable, Codable {
    /// Maximum pixel luminance.
    public let maxCLL: Double
    /// Maximum frame-average luminance.
    public let maxFALL: Double

    /// Creates a pair of absolute light levels.
    public init(maxCLL: Double, maxFALL: Double) {
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
    }

    func bytes() throws -> Data {
        var data = Data()
        try data.pngNits(maxCLL)
        try data.pngNits(maxFALL)
        return data
    }
}

/// Policy for the optional cLLI chunk.
public enum PNGContentLightLevelPolicy: Sendable, Hashable, Codable {
    /// Measure luminance after encoding and quantization.
    case recalculateFromPixels
    /// Carry source levels through an uncropped HDR export.
    case preserveSource
    /// Exclude content light metadata.
    case omit
    /// Omit levels when their meaning is unknown.
    case unknown
}

/// Precision of each PNG channel.
public enum StillPNGExportBitDepth: Int, Sendable, Hashable, Codable {
    /// Unsigned byte.
    case bit8 = 8
    /// Big-endian unsigned word.
    case bit16 = 16
}

/// Target color encoding for a still.
public enum HDRStillExportMode: Sendable, Hashable, Codable {
    /// Full-range BT.2020 with ST 2084.
    case hdrPQ16Bit
    /// Full-range BT.2020 with HLG.
    case hdrHLG16Bit
    /// BT.2390 reference rendering with sRGB primaries and transfer.
    case sdrToneMapped(targetPeakNits: Double = 100, bitDepth: StillPNGExportBitDepth = .bit8)
}

/// Explicit opt-in and color policy for PNG creation.
public struct HDRStillExportOptions: Sendable, Hashable {
    /// Must enable the HDR still export capability.
    public var configuration: PsychoFrameConfiguration
    /// Target encoding.
    public var mode: HDRStillExportMode
    /// Fallback scale when the input does not specify one.
    public var linearLuminanceScale: LinearLuminanceScale
    /// Reference display for HLG encoding and decoding.
    public var hlgAssumptions: HLGDisplayAssumptions
    /// Light level metadata policy.
    public var contentLightLevelPolicy: PNGContentLightLevelPolicy
    /// Optional source color corrections.
    public var colorOverride: ColorOverride?
    /// Explicit mastering metadata, overriding the input.
    public var masteringDisplay: MasteringDisplayVolume?
    /// Source light levels for the preservation policy.
    public var contentLightLevel: ContentLightLevelInfo?

    /// Creates a request. The default configuration leaves export disabled.
    public init(configuration: PsychoFrameConfiguration = .default, mode: HDRStillExportMode = .hdrPQ16Bit,
                linearLuminanceScale: LinearLuminanceScale = .sdrReferenceWhite(),
                hlgAssumptions: HLGDisplayAssumptions = .init(),
                contentLightLevelPolicy: PNGContentLightLevelPolicy = .recalculateFromPixels,
                colorOverride: ColorOverride? = nil, masteringDisplay: MasteringDisplayVolume? = nil,
                contentLightLevel: ContentLightLevelInfo? = nil) {
        self.configuration = configuration
        self.mode = mode
        self.linearLuminanceScale = linearLuminanceScale
        self.hlgAssumptions = hlgAssumptions
        self.contentLightLevelPolicy = contentLightLevelPolicy
        self.colorOverride = colorOverride
        self.masteringDisplay = masteringDisplay
        self.contentLightLevel = contentLightLevel
    }
}

/// PNG bytes and metadata actually written.
public struct HDRStillExportResult: Sendable {
    /// Complete PNG file.
    public let pngData: Data
    /// Exported width in pixels.
    public let width: Int
    /// Exported height in pixels.
    public let height: Int
    /// Bits per component.
    public let bitDepth: Int
    /// RGB encoding.
    public let cICP: PNGColorInformation
    /// Quantized mastering metadata.
    public let mDCV: MasteringDisplayVolume?
    /// Quantized content levels.
    public let cLLI: ContentLightLevelInfo?
    /// Color processing and omissions.
    public let provenance: ProcessingProvenance
}

/// Failures specific to PNG coding or still file admission.
public enum StillImageError: Error, Sendable, Equatable {
    /// The specified capability is disabled.
    case capabilityDisabled(PsychoFrameCapability)
    /// Unsupported or malformed data.
    case invalidImage
    /// An input or allocation exceeds the configured bound.
    case sizeLimitExceeded
    /// A zlib stream could not be encoded.
    case compressionFailed
}

extension Data {
    mutating func pngAppend<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    mutating func pngNits(_ value: Double) throws {
        guard value >= 0, let code = UInt32(exactly: (value * 10_000).rounded()) else {
            throw PixelBufferError.invalidLuminance
        }
        pngAppend(code)
    }

    func pngCRC(_ range: Range<Int>) -> UInt32 {
        withUnsafeBytes { bytes in
            UInt32(crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress?.advanced(by: range.lowerBound), UInt32(range.count)))
        }
    }

    mutating func chunk(_ type: String, _ payload: Data) {
        pngAppend(UInt32(payload.count))
        let start = count
        append(contentsOf: type.utf8)
        append(payload)
        pngAppend(pngCRC(start..<count))
    }
}

enum PNGCodec {
    static let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])

    static func compress(_ data: Data) throws -> Data {
        var length = compressBound(UInt(data.count))
        var result = Data(count: Int(length))
        let status = result.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compress2(dst.bindMemory(to: UInt8.self).baseAddress, &length,
                          src.bindMemory(to: UInt8.self).baseAddress, UInt(src.count), Z_DEFAULT_COMPRESSION)
            }
        }
        guard status == Z_OK else { throw StillImageError.compressionFailed }
        result.count = Int(length)
        return result
    }

    static func mastering(_ data: Data) -> MasteringDisplayVolume {
        func point(_ i: Int) -> CGPoint {
            CGPoint(x: Double(data.png16(i)) / 50_000, y: Double(data.png16(i + 2)) / 50_000)
        }
        return .init(red: point(0), green: point(4), blue: point(8), whitePoint: point(12),
                     maxLuminance: Double(data.png32(16)) / 10_000, minLuminance: Double(data.png32(20)) / 10_000)
    }

    static func levels(_ data: Data) -> ContentLightLevelInfo {
        .init(maxCLL: Double(data.png32(0)) / 10_000, maxFALL: Double(data.png32(4)) / 10_000)
    }
}

extension Data {
    func png16(_ i: Int) -> UInt16 {
        withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt16.self)) }
    }

    func png32(_ i: Int) -> UInt32 {
        withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self)) }
    }
}

private struct HDRStillExporter {
    let source: ColorSource
    let options: HDRStillExportOptions
    let tag: PNGColorInformation
    let depth: Int
    let width: Int
    let height: Int
    let oriented: Bool

    init(input: HostPixelBufferInput? = nil, frame: SoftwareVideoFrame? = nil, options: HDRStillExportOptions) throws {
        guard options.configuration.isEnabled(.hdrStillExport) else {
            throw StillImageError.capabilityDisabled(.hdrStillExport)
        }
        self.options = options
        var peak = 100.0
        switch options.mode {
        case .hdrPQ16Bit:
            tag = .init(primaries: 9, transfer: 16, fullRange: 1)
            depth = 16
        case .hdrHLG16Bit:
            tag = .init(primaries: 9, transfer: 18, fullRange: 1)
            depth = 16
        case .sdrToneMapped(let target, let bits):
            peak = target
            tag = .init(primaries: 1, transfer: 13, fullRange: 1)
            depth = bits.rawValue
        }
        let sample = ColorSampleOptions(targetPeakNits: peak, hlgAssumptions: options.hlgAssumptions,
                                        colorOverride: options.colorOverride)
        source = try ColorSource(input: input, frame: frame, options: sample, scale: options.linearLuminanceScale)
        let angle = source.transform.rotationDegrees
        guard angle.truncatingRemainder(dividingBy: 90) == 0 else { throw PixelBufferError.invalidFormat }
        let swap = angle.truncatingRemainder(dividingBy: 180) != 0
        oriented = source.transform != DisplayTransform()
        width = swap ? source.crop.height : source.crop.width
        height = swap ? source.crop.width : source.crop.height
        guard width <= Int32.max, height <= Int32.max, Int128(width) * Int128(height) <= 100_000_000 else {
            throw StillImageError.sizeLimitExceeded
        }
    }

    private func signal(_ nits: RGB) -> RGB {
        let pipe = source.pipeline
        switch options.mode {
        case .hdrPQ16Bit: return (pipe.to2020 * nits).channels(HDRColorMath.pq)
        case .hdrHLG16Bit: return pipe.hlg.signal(simd_max(.zero, pipe.to2020 * nits))
        case .sdrToneMapped: return pipe.sdrLinear(nits).bounded.channels(HDRColorMath.srgb)
        }
    }

    private func light(_ codes: RGB) -> Double {
        switch options.mode {
        case .hdrPQ16Bit: HDRColorMath.luma2020(codes.channels(HDRColorMath.pqNits))
        case .hdrHLG16Bit: HDRColorMath.luma2020(source.pipeline.hlg.display(codes))
        case .sdrToneMapped(let target, _): dot(codes.channels(HDRColorMath.inverseSRGB), RGB(0.2126, 0.7152, 0.0722)) * target
        }
    }

    private func raster() throws -> (Data, ContentLightLevelInfo) {
        let channels = source.hasAlpha ? 4 : 3
        let stride = channels * (depth / 8)
        let maximum = depth == 16 ? 65535.0 : 255.0
        var rows = Data(count: height * (1 + width * stride))
        var peak = 0.0
        var total = 0.0
        try rows.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var index = 0
            for y in 0..<height {
                try Task.checkCancellation()
                bytes[index] = 1 // Sub, applied to bytes in network order.
                index += 1
                for x in 0..<width {
                    let xy = try oriented ? source.coordinate(
                        CGPoint(x: (Double(x) + 0.5) / Double(width), y: (Double(y) + 0.5) / Double(height)), apply: true)
                        : (source.crop.x + x, source.crop.y + y)
                    let pixel = try source.pixel(xy.0, xy.1)
                    let nits = source.pipeline.linear(pixel.rgb)
                    let rgb = signal(nits)
                    guard nits.finite, rgb.finite else { throw PixelBufferError.invalidLuminance }
                    let codes = rgb.bounded.channels { ($0 * maximum).rounded() }
                    if options.contentLightLevelPolicy == .recalculateFromPixels {
                        let value = light(codes / maximum)
                        peak = max(peak, value)
                        total += value
                    }
                    for i in 0..<channels {
                        let code = i == 3 ? UInt16((min(1, max(0, pixel.alpha)) * maximum).rounded()) : UInt16(codes[i])
                        if depth == 16 {
                            bytes[index] = UInt8(code >> 8)
                            index += 1
                        }
                        bytes[index] = UInt8(truncatingIfNeeded: code)
                        index += 1
                    }
                }
                for i in Swift.stride(from: index - 1, through: index - width * stride + stride, by: -1) {
                    bytes[i] &-= bytes[i - stride]
                }
            }
        }
        return (rows, .init(maxCLL: peak, maxFALL: total / Double(width * height)))
    }

    func encode() throws -> HDRStillExportResult {
        var png = PNGCodec.signature
        var header = Data()
        header.pngAppend(UInt32(width))
        header.pngAppend(UInt32(height))
        header.append(contentsOf: [UInt8(depth), source.hasAlpha ? 6 : 2, 0, 0, 0])
        png.chunk("IHDR", header)
        png.chunk("cICP", tag.bytes)
        let sdr = tag.transfer == 13
        let mastering = options.masteringDisplay ?? source.input?.masteringDisplayVolume ?? source.pipeline.color.masteringDisplay.map { (display: MasteringDisplay) -> MasteringDisplayVolume in
            MasteringDisplayVolume(red: .init(x: display.red.x, y: display.red.y), green: .init(x: display.green.x, y: display.green.y),
                                    blue: .init(x: display.blue.x, y: display.blue.y), whitePoint: .init(x: display.whitePoint.x, y: display.whitePoint.y),
                                    maxLuminance: display.maxLuminance, minLuminance: display.minLuminance)
        }
        let volume = sdr ? nil : try mastering?.bytes()
        if let volume { png.chunk("mDCV", volume) }
        let (rows, measured) = try raster()
        var levels: Data?
        var warnings = [String]()
        switch options.contentLightLevelPolicy {
        case .recalculateFromPixels: levels = try measured.bytes()
        case .preserveSource:
            if source.cropped || sdr {
                warnings.append("Omitted source cLLI after cropping or tone mapping.")
            } else {
                let original = options.contentLightLevel ?? source.input?.contentLightLevelInfo ?? source.pipeline.color.contentLightLevel.map {
                    ContentLightLevelInfo(maxCLL: Double($0.maxCLL), maxFALL: Double($0.maxFALL))
                }
                levels = try original?.bytes()
            }
        case .omit, .unknown: break
        }
        if let levels { png.chunk("cLLI", levels) }
        png.chunk("IDAT", try PNGCodec.compress(rows))
        png.chunk("IEND", Data())
        return .init(pngData: png, width: width, height: height, bitDepth: depth, cICP: tag,
                     mDCV: volume.map(PNGCodec.mastering), cLLI: levels.map(PNGCodec.levels),
                     provenance: source.provenance("HDRStillExporter", output: "PNG \(depth)-bit",
                                                   domain: sdr ? .toneMappedSDR : .normalizedRGB, warnings: warnings))
    }
}

extension PsychoFrameTools {
    /// Encodes a packed still, preserving precision through the final quantization.
    public static func encodeStillPNG(_ input: HostPixelBufferInput, options: HDRStillExportOptions = .init()) throws -> HDRStillExportResult {
        try HDRStillExporter(input: input, options: options).encode()
    }

    /// Encodes the visible rectangle of an owned software picture.
    public static func encodeStillPNG(_ frame: SoftwareVideoFrame, options: HDRStillExportOptions = .init()) throws -> HDRStillExportResult {
        try HDRStillExporter(frame: frame, options: options).encode()
    }

    /// Encodes packed pixels and atomically replaces a local PNG file.
    @concurrent public static func exportStillPNG(_ input: HostPixelBufferInput, to url: URL,
        options: HDRStillExportOptions = .init()) async throws -> HDRStillExportResult {
        try encodeStillPNG(input, options: options).write(to: url)
    }

    /// Encodes an owned software picture and atomically replaces a local PNG file.
    @concurrent public static func exportStillPNG(_ frame: SoftwareVideoFrame, to url: URL,
        options: HDRStillExportOptions = .init()) async throws -> HDRStillExportResult {
        try encodeStillPNG(frame, options: options).write(to: url)
    }
}

private extension HDRStillExportResult {
    func write(to url: URL) throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL else { throw StillImageError.invalidImage }
        try pngData.write(to: url, options: .atomic)
        return self
    }
}
