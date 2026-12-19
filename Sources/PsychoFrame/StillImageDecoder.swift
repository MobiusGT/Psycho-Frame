import ReelCore
import CoreGraphics
import Foundation
import ImageIO
import zlib

/// Admission limits for the encoded file and each expanded pixel allocation.
public struct StillImageDecodeOptions: Sendable, Hashable, Codable {
    /// Largest allowed width or height.
    public var maximumDimension: Int
    /// Upper bound on the number of pixels.
    public var maximumPixelCount: Int
    /// Upper bound in bytes per file or working buffer.
    public var maximumBytes: Int
    /// Desired alpha association. Nil retains the decoder's native association.
    public var alphaMode: AlphaMode?
    /// Light scale for relative RGB samples.
    public var linearLuminanceScale: LinearLuminanceScale

    /// Creates bounded still decoding settings.
    public init(maximumDimension: Int = 16_384, maximumPixelCount: Int = 64_000_000,
                maximumBytes: Int = 512 * 1024 * 1024, alphaMode: AlphaMode? = nil,
                linearLuminanceScale: LinearLuminanceScale = .sdrReferenceWhite()) {
        self.maximumDimension = maximumDimension
        self.maximumPixelCount = maximumPixelCount
        self.maximumBytes = maximumBytes
        self.alphaMode = alphaMode
        self.linearLuminanceScale = linearLuminanceScale
    }

    func check(_ size: VideoSize, stride: Int, extra: Int = 0) throws {
        guard size.width > 0, size.height > 0, size.width <= maximumDimension, size.height <= maximumDimension,
              size.width <= Int32.max, size.height <= Int32.max,
              size.width * size.height <= maximumPixelCount,
              Int128(size.width * stride + extra) * Int128(size.height) <= maximumBytes else {
            throw StillImageError.sizeLimitExceeded
        }
    }
}

/// Color profile reported by ImageIO before conversion.
public struct ICCProfileInfo: Sendable, Hashable {
    /// Profile description from the image properties.
    public let name: String?
    /// ICC representation of the source color space.
    public let data: Data
}

/// Auxiliary HDR gain map evidence. The base image remains independently accessible.
public struct HDRGainMapInfo: Sendable, Hashable {
    /// ImageIO auxiliary type identifier.
    public let type: String
    /// Auxiliary data description as a binary property list.
    public let dataDescription: Data?
    /// Gain map metadata serialized as XMP, if supplied.
    public let metadata: Data?
}

/// Owned source pixels and their file-level color information.
public struct DecodedStillImage: Sendable {
    /// Packed, validated pixels in storage orientation.
    public let input: HostPixelBufferInput
    /// File and decoded color evidence.
    public let colorProvenance: ColorMetadataProvenance
    /// Original PNG coding information.
    public let cICP: PNGColorInformation?
    /// Original mastering display color volume.
    public var masteringDisplay: MasteringDisplayVolume? { input.masteringDisplayVolume }
    /// Original content light levels.
    public var contentLightLevel: ContentLightLevelInfo? { input.contentLightLevelInfo }
    /// Source color profile when supplied.
    public let iccProfile: ICCProfileInfo?
    /// Auxiliary gain map, if present.
    public let gainMap: HDRGainMapInfo?
    /// Decoder and working format record.
    public let provenance: ProcessingProvenance

    /// Copies pixels into an owned RGB frame, undoing alpha premultiplication for comparison.
    public func makeSoftwareVideoFrame() throws -> SoftwareVideoFrame {
        let bits = input.color.bitDepth
        guard let stride = input.storage.bytesPerPixel else { throw PixelBufferError.invalidFormat }
        let descriptor = try SoftwarePlaneDescriptor(width: input.size.width, height: input.size.height,
            bytesPerRow: input.bytesPerRow, bitDepth: bits, components: stride * 8 / bits)
        var data = input.data
        if input.alphaMode == .premultiplied {
            associateAlpha(&data, bits: bits, premultiply: false)
        }
        return try SoftwareVideoFrame(data: data, planes: [descriptor], chromaSubsampling: .rgb,
            codedSize: input.size, identity: provenance.source.identity, colorProvenance: colorProvenance)
    }
}

private func associateAlpha(_ data: inout Data, bits: Int, premultiply: Bool) {
    data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
        func convert<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type) {
            let buffer = raw.bindMemory(to: T.self)
            for i in stride(from: 0, to: buffer.count, by: 4) {
                let a = Double(buffer[i + 3]) / Double(T.max)
                for j in i..<(i + 3) {
                    let value = Double(buffer[j]) * (premultiply ? a : a > 0 ? 1 / a : 0)
                    buffer[j] = T(min(Double(T.max), value.rounded()))
                }
            }
        }
        switch bits {
        case 8: convert(UInt8.self)
        case 16: convert(UInt16.self)
        default:
            let buffer = raw.bindMemory(to: Float.self)
            for i in stride(from: 0, to: buffer.count, by: 4) {
                let a = buffer[i + 3]
                for j in i..<(i + 3) { buffer[j] *= premultiply ? a : a > 0 ? 1 / a : 0 }
            }
        }
    }
}

private struct PNGInspection {
    var tag: PNGColorInformation?
    var volume: MasteringDisplayVolume?
    var levels: ContentLightLevelInfo?
    var hasProfile = false
    var size = VideoSize(width: 0, height: 0)
    var depth = 0
    var channels = 0
    var direct = false
    var stream = Data()

    init?(_ file: Data, options: StillImageDecodeOptions) throws {
        guard file.starts(with: PNGCodec.signature) else { return nil }
        var i = 8
        var seen = Set<String>()
        while i <= file.count - 12 {
            let length = Int(file.png32(i))
            guard length <= Int32.max, length <= file.count - i - 12 else { throw StillImageError.invalidImage }
            let name = String(decoding: file[(i + 4)..<(i + 8)], as: UTF8.self)
            let start = i + 8
            let end = start + length
            guard file.pngCRC((i + 4)..<end) == file.png32(end), i != 8 || name == "IHDR" else {
                throw StillImageError.invalidImage
            }
            if ["IHDR", "cICP", "mDCV", "cLLI"].contains(name) {
                guard seen.insert(name).inserted, stream.isEmpty else { throw StillImageError.invalidImage }
            }
            switch name {
            case "IHDR":
                guard length == 13 else { throw StillImageError.invalidImage }
                size = .init(width: Int(file.png32(start)), height: Int(file.png32(start + 4)))
                depth = Int(file[start + 8])
                channels = file[start + 9] == 6 ? 4 : 3
                direct = [2, 6].contains(file[start + 9]) && [8, 16].contains(depth) && file[start + 12] == 0
                try options.check(size, stride: direct ? channels * depth / 8 : 4, extra: 1)
            case "cICP":
                guard length == 4, file[start + 2] == 0, file[start + 3] <= 1 else { throw StillImageError.invalidImage }
                tag = .init(primaries: file[start], transfer: file[start + 1], fullRange: file[start + 3])
            case "mDCV":
                guard length == 24 else { throw StillImageError.invalidImage }
                volume = PNGCodec.mastering(file.subdata(in: start..<end))
            case "cLLI":
                guard length == 8 else { throw StillImageError.invalidImage }
                levels = PNGCodec.levels(file.subdata(in: start..<end))
            case "iCCP": hasProfile = true
            case "tRNS": direct = false
            case "IDAT": stream.append(file[start..<end])
            case "IEND":
                guard length == 0, end + 4 == file.count, !stream.isEmpty else { throw StillImageError.invalidImage }
                return
            default: break
            }
            i = end + 4
        }
        throw StillImageError.invalidImage
    }

    // Decode native RGB(A) rows without an intermediate premultiplied drawing surface.
    func unpack() throws -> Data {
        let stride = channels * depth / 8
        let row = size.width * stride
        var length = UInt((row + 1) * size.height)
        var data = Data(count: Int(length))
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let bytes = buffer.bindMemory(to: UInt8.self)
            let status = stream.withUnsafeBytes {
                uncompress(bytes.baseAddress, &length, $0.bindMemory(to: UInt8.self).baseAddress, UInt($0.count))
            }
            guard status == Z_OK, length == bytes.count else { throw StillImageError.invalidImage }
            for y in 0..<size.height {
                try Task.checkCancellation()
                let filter = bytes[y * (row + 1)]
                for x in 0..<row {
                    let i = y * row + x
                    let a = x >= stride ? bytes[i - stride] : 0
                    let b = y > 0 ? bytes[i - row] : 0
                    let c = x >= stride && y > 0 ? bytes[i - row - stride] : 0
                    let predictor: UInt8
                    switch filter {
                    case 0: predictor = 0
                    case 1: predictor = a
                    case 2: predictor = b
                    case 3: predictor = UInt8((Int(a) + Int(b)) / 2)
                    case 4:
                        let pa = abs(Int(b) - Int(c))
                        let pb = abs(Int(a) - Int(c))
                        let pc = abs(Int(a) + Int(b) - 2 * Int(c))
                        predictor = pa <= pb && pa <= pc ? a : pb <= pc ? b : c
                    default: throw StillImageError.invalidImage
                    }
                    bytes[i] = bytes[i + y + 1] &+ predictor
                }
            }
            if depth == 16 {
                for i in Swift.stride(from: 0, to: row * size.height, by: 2) { bytes.swapAt(i, i + 1) }
            }
        }
        data.count = row * size.height
        return data
    }
}

private struct StillImageDecoder {
    let source: CGImageSource
    let properties: [CFString: Any]
    let size: VideoSize
    let png: PNGInspection?
    let options: StillImageDecodeOptions

    init(_ data: Data, options: StillImageDecodeOptions) throws {
        guard data.count <= options.maximumBytes else { throw StillImageError.sizeLimitExceeded }
        self.options = options
        png = try PNGInspection(data.startIndex == 0 ? data : Data(data), options: options)
        let flags = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, flags),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, flags) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int else { throw StillImageError.invalidImage }
        size = VideoSize(width: w, height: h)
        if let png, png.size != size { throw StillImageError.invalidImage }
        try options.check(size, stride: 1)
        self.source = source
        self.properties = properties
    }

    func gainMap() -> HDRGainMapInfo? {
        for type in [kCGImageAuxiliaryDataTypeISOGainMap, kCGImageAuxiliaryDataTypeHDRGainMap] {
            guard let dict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [CFString: Any] else { continue }
            let description = dict[kCGImageAuxiliaryDataInfoDataDescription].flatMap {
                try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
            }
            var xmp: Data?
            if let value = dict[kCGImageAuxiliaryDataInfoMetadata], CFGetTypeID(value as CFTypeRef) == CGImageMetadataGetTypeID() {
                xmp = CGImageMetadataCreateXMPData(value as! CGImageMetadata, nil) as Data?
            }
            return .init(type: type as String, dataDescription: description, metadata: xmp)
        }
        return nil
    }

    func decode() throws -> DecodedStillImage {
        let flags = [kCGImageSourceShouldCache: false, kCGImageSourceShouldAllowFloat: true] as CFDictionary
        let depth = properties[kCGImagePropertyDepth] as? Int ?? 8
        let direct = png.map { $0.direct && (!$0.hasProfile || $0.tag != nil) } ?? false
        if !direct { try options.check(size, stride: depth > 16 ? 16 : depth > 8 ? 8 : 4) }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, flags),
              image.width == size.width, image.height == size.height,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw StillImageError.invalidImage }
        let profileName = properties[kCGImagePropertyProfileName] as? String
        var icc: ICCProfileInfo?
        if png?.hasProfile == true || profileName != nil, let bytes = image.colorSpace?.copyICCData() {
            icc = .init(name: profileName, data: bytes as Data)
        }
        let orientation = ImageOrientation(rawValue: properties[kCGImagePropertyOrientation] as? Int ?? 1) ?? .up
        let bits: Int
        let storage: HostPixelStorage
        var data: Data
        var alpha: AlphaMode
        var primaries = "bt709"
        var transfer = "iec61966-2-1"
        if let png, direct {
            bits = png.depth
            storage = bits == 16 ? (png.channels == 4 ? .rgba16 : .rgb16) : (png.channels == 4 ? .rgba8 : .rgb8)
            alpha = png.channels == 4 ? .straight : .none
            data = try png.unpack()
            if let tag = png.tag {
                primaries = [1: "bt709", 9: "bt2020", 12: "smpte432"][tag.primaries] ?? "unspecified"
                transfer = [1: "bt709", 8: "linear", 13: "iec61966-2-1", 16: "smpte2084", 18: "arib-std-b67"][tag.transfer] ?? "unspecified"
            }
        } else {
            let space = image.colorSpace?.name as String?
            let floating = image.bitmapInfo.contains(.floatComponents) || image.bitsPerComponent > 16
            let managed = floating || (space != CGColorSpace.sRGB as String && space != CGColorSpace.displayP3 as String)
            bits = managed ? 32 : max(image.bitsPerComponent, depth) > 8 ? 16 : 8
            storage = managed ? .rgba32Float : bits == 16 ? .rgba16 : .rgba8
            if managed { transfer = "linear" }
            else if space == CGColorSpace.displayP3 as String { primaries = "smpte432" }
            alpha = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) ? .none : .premultiplied
            data = try draw(image, bits: bits, alpha: alpha)
        }
        if alpha != .none, let desired = options.alphaMode, desired != alpha {
            if alpha == .premultiplied || desired == .premultiplied {
                associateAlpha(&data, bits: bits, premultiply: desired == .premultiplied)
            }
            alpha = desired
        }
        let color = ColorMetadata(primaries: primaries, transferFunction: transfer, yCbCrMatrix: "rgb",
                                  range: direct && png?.tag?.fullRange == 0 ? .limited : .full, bitDepth: bits,
                                  masteringDisplay: png?.volume.map {
                                      .init(red: .init(x: $0.red.x, y: $0.red.y), green: .init(x: $0.green.x, y: $0.green.y),
                                            blue: .init(x: $0.blue.x, y: $0.blue.y), whitePoint: .init(x: $0.whitePoint.x, y: $0.whitePoint.y),
                                            minLuminance: $0.minLuminance, maxLuminance: $0.maxLuminance)
                                  }, contentLightLevel: png?.levels.map {
                                      .init(maxCLL: Int($0.maxCLL.rounded()), maxFALL: Int($0.maxFALL.rounded()))
                                  }, displayTransform: orientation.transform)
        guard let stride = storage.bytesPerPixel else { throw PixelBufferError.invalidFormat }
        let input = try HostPixelBufferInput(size: size, storage: storage, data: data, bytesPerRow: stride * size.width,
            orientation: orientation, alphaMode: alpha, color: color, linearLuminanceScale: options.linearLuminanceScale,
            masteringDisplayVolume: png?.volume, contentLightLevelInfo: png?.levels)
        let pixels = try ColorSource(input: input, options: .init())
        let provenance = pixels.provenance(direct ? "PNG" : "ImageIO", output: String(describing: storage),
                                           domain: transfer == "linear" ? .linearRGB : .normalizedRGB, decoded: true)
        return .init(input: input, colorProvenance: pixels.evidence, cICP: png?.tag, iccProfile: icc,
                     gainMap: gainMap(), provenance: provenance)
    }

    func draw(_ image: CGImage, bits: Int, alpha: AlphaMode) throws -> Data {
        try options.check(size, stride: bits / 2)
        let row = size.width * (bits / 2)
        let space = bits == 32 ? CGColorSpace(name: CGColorSpace.extendedLinearSRGB) : image.colorSpace
        guard let space else { throw StillImageError.invalidImage }
        var info = CGBitmapInfo(rawValue: alpha == .none ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue)
        if bits == 32 { info.formUnion([.floatComponents, .byteOrder32Little]) }
        if bits == 16 { info.insert(.byteOrder16Little) }
        var data = Data(count: row * size.height)
        try data.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: size.width, height: size.height,
                bitsPerComponent: bits, bytesPerRow: row, space: space, bitmapInfo: info.rawValue) else {
                throw StillImageError.invalidImage
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        return data
    }
}

extension PsychoFrameTools {
    /// Reads a local still under the file and pixel limits, outside the caller's actor.
    @concurrent public static func decodeStillImage(from url: URL, options: StillImageDecodeOptions = .init()) async throws -> DecodedStillImage {
        try Task.checkCancellation()
        guard url.isFileURL else { throw StillImageError.invalidImage }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard options.maximumBytes > 0, try file.seekToEnd() <= options.maximumBytes else { throw StillImageError.sizeLimitExceeded }
        try file.seek(toOffset: 0)
        guard let data = try file.read(upToCount: options.maximumBytes) else { throw StillImageError.invalidImage }
        try Task.checkCancellation()
        return try decodeStillImage(from: data, options: options)
    }

    /// Decodes the primary image and preserves its orientation and auxiliary evidence.
    public static func decodeStillImage(from data: Data, options: StillImageDecodeOptions = .init()) throws -> DecodedStillImage {
        try StillImageDecoder(data, options: options).decode()
    }
}
