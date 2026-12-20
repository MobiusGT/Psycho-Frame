import CoreGraphics
import CoreVideo
import CReelDeps
import Foundation
import ReelEngine

/// Per-session VUI color override allowing host apps to correct missing or mistagged DVD/fansub metadata.
public struct ColorOverride: Sendable, Hashable, Codable {
    /// Color primaries to assume for display. Raw values are FFmpeg names.
    public enum Primaries: String, Sendable, Hashable, Codable, CaseIterable {
        /// BT.709 (HD).
        case bt709 = "bt709"
        /// BT.2020 (UHD, HDR10 and HLG).
        case bt2020 = "bt2020"
        /// Display P3 (SMPTE EG 432-1, D65 white).
        case displayP3 = "smpte432"
        /// DCI-P3 (SMPTE RP 431-2, DCI white).
        case dciP3 = "smpte431"
        /// BT.470 System B/G (625-line PAL).
        case bt470bg = "bt470bg"
        /// SMPTE 170M (525-line NTSC, BT.601).
        case smpte170m = "smpte170m"
        /// SMPTE 240M (early HDTV).
        case smpte240m = "smpte240m"

        var cvAttachment: String {
            switch self {
            case .bt709: kCVImageBufferColorPrimaries_ITU_R_709_2 as String
            case .bt2020: kCVImageBufferColorPrimaries_ITU_R_2020 as String
            case .displayP3: kCVImageBufferColorPrimaries_P3_D65 as String
            case .dciP3: kCVImageBufferColorPrimaries_DCI_P3 as String
            case .bt470bg: kCVImageBufferColorPrimaries_EBU_3213 as String
            case .smpte170m, .smpte240m: kCVImageBufferColorPrimaries_SMPTE_C as String
            }
        }
    }

    /// Transfer function to assume for display. Raw values are FFmpeg names.
    public enum Transfer: String, Sendable, Hashable, Codable, CaseIterable {
        /// BT.709 SDR gamma.
        case bt709 = "bt709"
        /// SMPTE 170M SDR gamma (same curve as BT.709).
        case smpte170m = "smpte170m"
        /// sRGB (IEC 61966-2-1).
        case srgb = "iec61966-2-1"
        /// Linear light.
        case linear = "linear"
        /// Pure 2.2 gamma.
        case gamma22 = "bt470m"
        /// PQ (SMPTE ST 2084), used by HDR10.
        case pq = "smpte2084"
        /// Hybrid Log-Gamma (ARIB STD-B67).
        case hlg = "arib-std-b67"

        var cvAttachment: String {
            switch self {
            case .bt709, .smpte170m: kCVImageBufferTransferFunction_ITU_R_709_2 as String
            case .srgb: kCVImageBufferTransferFunction_sRGB as String
            case .linear: kCVImageBufferTransferFunction_Linear as String
            case .gamma22: kCVImageBufferTransferFunction_UseGamma as String
            case .pq: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
            case .hlg: kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
            }
        }

        var gammaLevel: Double? {
            self == .gamma22 ? 2.2 : nil
        }
    }

    /// YCbCr to RGB matrix to assume for display. Raw values are FFmpeg names.
    public enum Matrix: String, Sendable, Hashable, Codable, CaseIterable {
        /// BT.709 (HD).
        case bt709 = "bt709"
        /// BT.601 (SD, SMPTE 170M).
        case bt601 = "smpte170m"
        /// BT.470 System B/G (PAL SD, same coefficients as BT.601).
        case bt470bg = "bt470bg"
        /// BT.2020 non-constant luminance (UHD, HDR10 and HLG).
        case bt2020 = "bt2020nc"
        /// SMPTE 240M.
        case smpte240m = "smpte240m"

        var cvAttachment: String {
            switch self {
            case .bt709: kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
            case .bt601, .bt470bg: kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String
            case .bt2020: kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
            case .smpte240m: kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String
            }
        }
    }

    /// Primaries override, or `nil` to keep the stream's tag.
    public var primaries: Primaries?
    /// Transfer override, or `nil` to keep the stream's tag.
    public var transfer: Transfer?
    /// Matrix override, or `nil` to keep the stream's tag.
    public var matrix: Matrix?
    /// Range override, or `nil` to keep the stream's flag.
    public var range: ColorMetadata.Range?

    /// Chroma siting override, or `nil` to retain source siting.
    public var chromaLocation: ChromaLocation?
    /// Field ordering override, or `nil` to retain source ordering.
    public var fieldOrder: VideoFieldOrder?

    /// Creates an override. Fields left `nil` keep the stream's own tags.
    public init(
        primaries: Primaries? = nil,
        transfer: Transfer? = nil,
        matrix: Matrix? = nil,
        range: ColorMetadata.Range? = nil,
        chromaLocation: ChromaLocation? = nil,
        fieldOrder: VideoFieldOrder? = nil
    ) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
        self.chromaLocation = chromaLocation
        self.fieldOrder = fieldOrder
    }

    /// True when no field overrides anything.
    public var isEmpty: Bool {
        primaries == nil && transfer == nil && matrix == nil && range == nil && chromaLocation == nil && fieldOrder == nil
    }
}

extension ColorMetadata {
    /// Returns a copy of this metadata with any non-nil fields from `override` applied.
    public func applying(_ override: ColorOverride?) -> ColorMetadata {
        guard let override, !override.isEmpty else { return self }
        return ColorMetadata(
            primaries: override.primaries?.rawValue ?? primaries,
            transferFunction: override.transfer?.rawValue ?? transferFunction,
            yCbCrMatrix: override.matrix?.rawValue ?? yCbCrMatrix,
            range: override.range ?? range,
            chromaLocation: override.chromaLocation?.rawValue ?? chromaLocation,
            bitDepth: bitDepth,
            masteringDisplay: masteringDisplay,
            contentLightLevel: contentLightLevel,
            dolbyVision: override.transfer != nil ? nil : dolbyVision,
            fieldOrder: override.fieldOrder ?? fieldOrder,
            sampleAspectRatio: sampleAspectRatio,
            displayTransform: displayTransform,
            containerCropRect: containerCropRect
        )
    }

    var isHDRTransfer: Bool {
        isPQ || isHLG
    }

    /// Maps the effective YCbCr matrix name to FFmpeg's `SWS_CS_*` constant, using QuickTime/Reel's
    /// SD/HD heuristic when unspecified.
    func swsColorspace(width: Int, height: Int) -> Int32 {
        switch yCbCrMatrix?.lowercased() {
        case "bt709":
            return SWS_CS_ITU709
        case "smpte170m", "bt470bg", "bt601", "itu601":
            return SWS_CS_ITU601
        case "bt2020nc", "bt2020c", "bt2020":
            return SWS_CS_BT2020
        case "smpte240m":
            return SWS_CS_SMPTE240M
        case "fcc":
            return SWS_CS_FCC
        default:
            return VideoColor.isStandardDefinition(width: width, height: height) ? SWS_CS_ITU601 : SWS_CS_ITU709
        }
    }

    /// Resolves effective range (limited vs full), falling back to the pixel buffer FourCC if unspecified.
    func effectiveIsFullRange(pixelFormat: OSType) -> Bool {
        switch range {
        case .full:
            return true
        case .limited:
            return false
        case .unspecified:
            switch pixelFormat {
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
                return true
            default:
                return false
            }
        }
    }

    var cvPrimariesAttachment: CFString? {
        switch primaries?.lowercased() {
        case "bt709": kCVImageBufferColorPrimaries_ITU_R_709_2
        case "bt2020": kCVImageBufferColorPrimaries_ITU_R_2020
        case "smpte432": kCVImageBufferColorPrimaries_P3_D65
        case "smpte431": kCVImageBufferColorPrimaries_DCI_P3
        case "bt470bg": kCVImageBufferColorPrimaries_EBU_3213
        case "smpte170m", "smpte240m": kCVImageBufferColorPrimaries_SMPTE_C
        default: nil
        }
    }

    var cvTransferAttachment: CFString? {
        switch transferFunction?.lowercased() {
        case "bt709", "smpte170m", "bt2020-10", "bt2020-12": kCVImageBufferTransferFunction_ITU_R_709_2
        case "smpte2084": kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case "arib-std-b67": kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case "linear": kCVImageBufferTransferFunction_Linear
        case "iec61966-2-1": kCVImageBufferTransferFunction_sRGB
        case "bt470m": kCVImageBufferTransferFunction_UseGamma
        case "smpte240m": kCVImageBufferTransferFunction_SMPTE_240M_1995
        default: nil
        }
    }

    /// Best matching SDR `CGColorSpace` for `makeCGImage()`.
    func cgColorSpace(width: Int, height: Int) -> CGColorSpace {
        let name: CFString = switch primaries?.lowercased() {
        case "bt2020":
            CGColorSpace.itur_2020
        case "smpte432":
            CGColorSpace.displayP3
        case "smpte431":
            CGColorSpace.dcip3
        case "bt709":
            transferFunction?.lowercased() == "iec61966-2-1" ? CGColorSpace.sRGB : CGColorSpace.itur_709
        case "smpte170m", "bt470bg":
            CGColorSpace.sRGB
        default:
            VideoColor.isStandardDefinition(width: width, height: height) ? CGColorSpace.sRGB : CGColorSpace.itur_709
        }
        return CGColorSpace(name: name) ?? CGColorSpaceCreateDeviceRGB()
    }
}

/// Independent color evidence, resolved field by field in increasing priority order.
public struct ColorMetadataProvenance: Sendable, Hashable, Codable {
    /// Tags supplied by the container.
    public let container: ColorMetadata?
    /// Codec bitstream tags.
    public let bitstream: ColorMetadata?
    /// Decoded picture tags.
    public let perFrame: ColorMetadata?
    /// Explicit host corrections.
    public let override: ColorOverride?

    /// Frame over bitstream over container, followed by host corrections.
    /// Bit depth comes from the most specific supplied snapshot.
    public let effective: ColorMetadata

    /// Records unmodified snapshots, including conflicting tags.
    public init(container: ColorMetadata? = nil, bitstream: ColorMetadata? = nil,
                perFrame: ColorMetadata? = nil, override: ColorOverride? = nil) {
        self.container = container
        self.bitstream = bitstream
        self.perFrame = perFrame
        self.override = override
        let layers = [perFrame, bitstream, container].compactMap { $0 }
        func tag(_ key: KeyPath<ColorMetadata, String?>) -> String? {
            layers.lazy.compactMap { $0[keyPath: key] }.first { !["", "unknown", "unspecified"].contains($0) }
        }
        effective = ColorMetadata(
            primaries: tag(\.primaries), transferFunction: tag(\.transferFunction),
            yCbCrMatrix: tag(\.yCbCrMatrix), range: layers.first { $0.range != .unspecified }?.range ?? .unspecified,
            chromaLocation: tag(\.chromaLocation), bitDepth: layers.first?.bitDepth ?? 8,
            masteringDisplay: layers.compactMap(\.masteringDisplay).first,
            contentLightLevel: layers.compactMap(\.contentLightLevel).first,
            dolbyVision: layers.compactMap(\.dolbyVision).first,
            fieldOrder: layers.first { $0.fieldOrder != .unknown }?.fieldOrder ?? .unknown,
            sampleAspectRatio: layers.compactMap(\.sampleAspectRatio).first,
            displayTransform: layers.compactMap(\.displayTransform).first,
            containerCropRect: layers.compactMap(\.containerCropRect).first
        ).applying(override)
    }

    init(container: ColorMetadata?, bitstream: ColorMetadata?, perFrame: ColorMetadata?,
         override: ColorOverride?, effective: ColorMetadata) {
        self.container = container
        self.bitstream = bitstream
        self.perFrame = perFrame
        self.override = override
        self.effective = effective
    }

    func applying(_ override: ColorOverride?) -> Self {
        guard let override, !override.isEmpty else { return self }
        return Self(container: container, bitstream: bitstream, perFrame: perFrame,
                    override: override, effective: effective.applying(override))
    }
}
