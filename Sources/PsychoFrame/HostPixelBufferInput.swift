import Foundation

/// Physical meaning of linear RGB values.
public enum LinearLuminanceScale: Sendable, Hashable, Codable {
    /// A component of one represents SDR reference white.
    case sdrReferenceWhite(nits: Double = 203.0)
    /// Components are absolute luminance in nits.
    case absoluteNits
    /// A component of one represents the specified peak.
    case normalizedPeak(nits: Double = 10_000.0)
}

/// EXIF orientation of stored pixels.
public enum ImageOrientation: Int, Sendable, Hashable, Codable {
    /// Unmodified.
    case up = 1
    /// Horizontal mirror.
    case upMirrored
    /// Rotate 180 degrees.
    case down
    /// Vertical mirror.
    case downMirrored
    /// Transpose across the main diagonal.
    case leftMirrored
    /// Rotate 90 degrees clockwise.
    case right
    /// Transpose across the opposite diagonal.
    case rightMirrored
    /// Rotate 90 degrees counterclockwise.
    case left
}

/// Relationship between color and alpha.
public enum AlphaMode: String, Sendable, Hashable, Codable {
    /// No alpha or an ignored alpha channel.
    case none
    /// Unassociated color.
    case straight
    /// Color multiplied by alpha.
    case premultiplied
}

/// Host-decoded packed pixels. Multi-byte components are little-endian.
public enum HostPixelStorage: Sendable, Hashable {
    /// Eight-bit unsigned RGB.
    case rgb8
    /// Eight-bit unsigned RGBA.
    case rgba8
    /// Sixteen-bit unsigned RGB.
    case rgb16
    /// Sixteen-bit unsigned RGBA.
    case rgba16
    /// Half-precision RGBA.
    case rgba16Float
    /// Single-precision RGBA.
    case rgba32Float
    /// Opaque host-owned Metal texture descriptor. The host retains the texture by identifier.
    case metalTexture(id: UUID, pixelFormat: UInt)

    /// Packed bytes per pixel, or nil for an opaque texture.
    public var bytesPerPixel: Int? {
        switch self {
        case .rgb8: 3
        case .rgba8: 4
        case .rgb16: 6
        case .rgba16, .rgba16Float: 8
        case .rgba32Float: 16
        case .metalTexture: nil
        }
    }
}

/// Validation failure for a supplied pixel layout.
public enum PixelBufferError: String, Sendable, Hashable, Codable {
    /// Empty dimensions or mismatched plane geometry.
    case invalidDimensions
    /// Rows overlap or their byte width cannot be represented.
    case invalidStride
    /// Active bytes fall outside the supplied storage.
    case insufficientStorage
    /// Inconsistent component layout or texture descriptor.
    case invalidFormat
    /// Linear scale is nonpositive or nonfinite.
    case invalidLuminance
}

extension PixelBufferError: Error {}

/// Validated packed pixels supplied by a host or decoded from a still image.
public struct HostPixelBufferInput: Sendable {
    /// Stored dimensions before EXIF orientation.
    public let size: VideoSize
    /// Original packing or host texture reference.
    public let storage: HostPixelStorage
    /// Packed CPU bytes, empty for Metal textures.
    public let data: Data
    /// Positive CPU stride, zero for textures.
    public let bytesPerRow: Int
    /// Transformation to display orientation.
    public let orientation: ImageOrientation
    /// Alpha association of the stored channels.
    public let alphaMode: AlphaMode
    /// Host-supplied color tags.
    public let color: ColorMetadata
    /// Interpretation of linear samples, when applicable.
    public let linearLuminanceScale: LinearLuminanceScale?
    /// Full precision PNG mastering metadata, when available.
    public let masteringDisplayVolume: MasteringDisplayVolume?
    /// Full precision PNG light levels, when available.
    public let contentLightLevelInfo: ContentLightLevelInfo?

    /// Validates and retains the original pixel representation. Omit data and stride for a texture.
    public init(size: VideoSize, storage: HostPixelStorage, data: Data = Data(), bytesPerRow: Int = 0,
                orientation: ImageOrientation = .up, alphaMode: AlphaMode = .none, color: ColorMetadata,
                linearLuminanceScale: LinearLuminanceScale? = nil,
                masteringDisplayVolume: MasteringDisplayVolume? = nil, contentLightLevelInfo: ContentLightLevelInfo? = nil) throws {
        try Self.validate(size: size, storage: storage, bytesPerRow: bytesPerRow, byteCount: data.count)
        if (storage == .rgb8 || storage == .rgb16) && alphaMode != .none { throw PixelBufferError.invalidFormat }
        switch linearLuminanceScale {
        case .sdrReferenceWhite(let nits), .normalizedPeak(let nits):
            guard nits.isFinite, nits > 0 else { throw PixelBufferError.invalidLuminance }
        default: break
        }
        self.size = size
        self.storage = storage
        self.data = data
        self.bytesPerRow = bytesPerRow
        self.orientation = orientation
        self.alphaMode = alphaMode
        self.color = color
        self.linearLuminanceScale = linearLuminanceScale
        self.masteringDisplayVolume = masteringDisplayVolume
        self.contentLightLevelInfo = contentLightLevelInfo
    }

    /// Checks dimensions, row width and the last active byte without requiring trailing row padding.
    public static func validate(size: VideoSize, storage: HostPixelStorage, bytesPerRow: Int, byteCount: Int) throws {
        guard size.width > 0, size.height > 0 else { throw PixelBufferError.invalidDimensions }
        guard let pixelBytes = storage.bytesPerPixel else {
            guard case .metalTexture(_, let format) = storage, format > 0, byteCount == 0, bytesPerRow == 0
            else { throw PixelBufferError.invalidFormat }
            return
        }
        let active = Int128(size.width) * Int128(pixelBytes)
        guard bytesPerRow >= active else { throw PixelBufferError.invalidStride }
        let end = Int128(size.height - 1) * Int128(bytesPerRow) + active
        guard byteCount >= end else { throw PixelBufferError.insufficientStorage }
    }
}
