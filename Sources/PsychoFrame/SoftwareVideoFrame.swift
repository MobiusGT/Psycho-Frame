import CryptoKit
import Foundation

/// Location of significant bits in each storage word.
public enum SampleBitAlignment: String, Sendable, Hashable, Codable {
    /// Right aligned.
    case lsb
    /// Left aligned.
    case msb
}

/// Component resolution relative to coded dimensions.
public enum ChromaSubsampling: String, Sendable, Hashable, Codable {
    /// Chroma sampled at half width and half height.
    case yuv420
    /// Chroma sampled at half width and full height.
    case yuv422
    /// Full-resolution YCbCr.
    case yuv444
    /// Single luminance plane.
    case gray
    /// Full-resolution RGB.
    case rgb
}

/// Geometry of one byte-addressable plane. Negative strides point from logical top to bottom.
public struct SoftwarePlaneDescriptor: Sendable, Hashable {
    /// Samples per row, counting an interleaved pair as one sample.
    public let width: Int
    /// Logical row count.
    public let height: Int
    /// Signed distance between consecutive logical rows.
    public let bytesPerRow: Int
    /// Storage bits per component.
    public let bitDepth: Int
    /// Significant bits per component.
    public let validBitDepth: Int
    /// Alignment of significant bits in their storage word.
    public let bitAlignment: SampleBitAlignment
    /// Offset of logical row zero from the start of the backing storage.
    public let byteOffset: Int
    /// Components per sample, such as two for interleaved chroma.
    public let components: Int
    /// Active bytes per row excluding padding.
    public let activeRowBytes: Int

    /// Checks component packing, stride and address arithmetic before binding storage.
    public init(width: Int, height: Int, bytesPerRow: Int, bitDepth: Int, validBitDepth: Int? = nil,
                bitAlignment: SampleBitAlignment = .lsb, byteOffset: Int = 0, components: Int = 1) throws {
        guard width > 0, height > 0 else { throw PixelBufferError.invalidDimensions }
        let valid = validBitDepth ?? bitDepth
        guard [8, 16, 32].contains(bitDepth), valid > 0, valid <= bitDepth, (1...4).contains(components)
        else { throw PixelBufferError.invalidFormat }
        let active = Int128(width) * Int128(components * (bitDepth / 8))
        guard let rowBytes = Int(exactly: active), abs(Int128(bytesPerRow)) >= active
        else { throw PixelBufferError.invalidStride }
        let last = Int128(byteOffset) + Int128(height - 1) * Int128(bytesPerRow)
        guard byteOffset >= 0, last >= 0, max(last, Int128(byteOffset)) + active <= Int.max
        else { throw PixelBufferError.insufficientStorage }
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.bitDepth = bitDepth
        self.validBitDepth = valid
        self.bitAlignment = bitAlignment
        self.byteOffset = byteOffset
        self.components = components
        activeRowBytes = rowBytes
    }

    fileprivate func range(row: Int) -> Range<Int> {
        let start = byteOffset + row * bytesPerRow
        return start..<(start + activeRowBytes)
    }
}

/// Immutable, independently owned software picture in canonical component order.
///
/// YCbCr frames store planes in `(Y, Cb, Cr)` or bi-planar `(Y, CbCr)` order.
/// Planar RGB frames (`chromaSubsampling == .rgb`, 3 or 4 planes) always store planes in canonical
/// `(R, G, B)` or `(R, G, B, A)` order (FFmpeg `gbrp*` and `gbrap*` planes are remapped on ingestion).
/// Packed RGB frames (`chromaSubsampling == .rgb`, 1 plane) store components in canonical `R, G, B[, A]` order.
public struct SoftwareVideoFrame: Sendable {
    /// Descriptors in checksum order.
    public let planes: [SoftwarePlaneDescriptor]
    /// Source chroma sampling geometry.
    public let chromaSubsampling: ChromaSubsampling
    /// Whether Cb and Cr are interleaved in a second plane.
    public var isBiPlanar: Bool { planes.count == 2 }
    /// Resolved chroma sample position.
    public var chromaLocation: ChromaLocation { colorProvenance.effective.chromaSiting }
    /// Resolved field order.
    public var fieldOrder: VideoFieldOrder { colorProvenance.effective.fieldOrder }
    /// Uncropped dimensions.
    public let codedSize: VideoSize
    /// Visible region in this frame's coded pixels (scaled when resized; original container geometry stays in `colorProvenance.container`).
    public var containerCropRect: VideoCropRect? { colorProvenance.effective.containerCropRect }
    /// Decoder and timeline identity.
    public let identity: FrameIdentity
    /// Color tags and resolution history.
    public let colorProvenance: ColorMetadataProvenance
    /// Owned dynamic HDR10+ metadata.
    public let hdr10Plus: HDR10PlusMetadata?
    /// Owned RPU metadata.
    public let dolbyVision: DolbyVisionMetadata?

    private let storage: [SIMD2<UInt64>]

    /// Copies the supplied storage into aligned Swift memory after validating every plane.
    /// RGB accepts three planar `(R, G, B)` planes, four planar `(R, G, B, A)` planes, or one packed RGB/RGBA plane.
    /// YCbCr requires both chroma components.
    public init(data: Data, planes: [SoftwarePlaneDescriptor], chromaSubsampling: ChromaSubsampling,
                codedSize: VideoSize, identity: FrameIdentity, colorProvenance: ColorMetadataProvenance,
                hdr10Plus: HDR10PlusMetadata? = nil, dolbyVision: DolbyVisionMetadata? = nil) throws {
        let width = codedSize.width
        let height = codedSize.height
        guard width > 0, height > 0 else { throw PixelBufferError.invalidDimensions }
        let layout: [Int]
        switch chromaSubsampling {
        case .gray: layout = [1]
        case .rgb:
            layout = planes.count == 1
                ? [planes.first?.components == 4 ? 4 : 3]
                : (planes.count == 4 ? [1, 1, 1, 1] : [1, 1, 1])
        default: layout = planes.count == 2 ? [1, 2] : [1, 1, 1]
        }
        guard planes.map(\.components) == layout else { throw PixelBufferError.invalidFormat }
        for (index, plane) in planes.enumerated() {
            let halfWidth = index > 0 && (chromaSubsampling == .yuv420 || chromaSubsampling == .yuv422)
            let halfHeight = index > 0 && chromaSubsampling == .yuv420
            guard plane.width == (halfWidth ? width / 2 + width % 2 : width),
                  plane.height == (halfHeight ? height / 2 + height % 2 : height)
            else { throw PixelBufferError.invalidDimensions }
            let last = plane.bytesPerRow < 0 ? 0 : plane.height - 1
            guard plane.range(row: last).upperBound <= data.count else { throw PixelBufferError.insufficientStorage }
        }
        let count = (data.count - 1) / 16 + 1
        var words = [SIMD2<UInt64>](repeating: .zero, count: count)
        _ = words.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        storage = words
        self.planes = planes
        self.chromaSubsampling = chromaSubsampling
        self.codedSize = codedSize
        self.identity = identity
        self.colorProvenance = colorProvenance
        self.hdr10Plus = hdr10Plus
        self.dolbyVision = dolbyVision
    }

    /// Provides a scoped active row slice or returns nil for out-of-range indices.
    public func withRow<T>(plane: Int, row: Int, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T? {
        guard planes.indices.contains(plane), (0..<planes[plane].height).contains(row) else { return nil }
        return try storage.withUnsafeBytes { bytes in
            try body(UnsafeRawBufferPointer(rebasing: bytes[planes[plane].range(row: row)]))
        }
    }

    /// SHA-256 bytes over all active rows in logical order, without stride padding or metadata.
    public func allPlaneSHA256() -> Data {
        var hash = SHA256()
        storage.withUnsafeBytes { bytes in
            for plane in planes {
                for row in 0..<plane.height {
                    hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[plane.range(row: row)]))
                }
            }
        }
        return Data(hash.finalize())
    }

    /// Lowercase hexadecimal representation of the all-plane SHA-256 digest.
    public func allPlaneChecksum() -> String {
        allPlaneSHA256().map { String(format: "%02x", $0) }.joined()
    }
}

extension SoftwareVideoFrame {
    // Share the immutable allocation when attaching the presentation request to an off-clock decode.
    init(sharing frame: Self, identity: FrameIdentity) {
        self.identity = identity
        planes = frame.planes
        chromaSubsampling = frame.chromaSubsampling
        codedSize = frame.codedSize
        colorProvenance = frame.colorProvenance
        hdr10Plus = frame.hdr10Plus
        dolbyVision = frame.dolbyVision
        storage = frame.storage
    }

    func withPlaneBytes(_ index: Int, _ body: (UnsafeRawPointer) -> Void) {
        storage.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { body(base.advanced(by: planes[index].byteOffset)) }
        }
    }
}
