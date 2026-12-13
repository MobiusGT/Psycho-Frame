import CoreGraphics
import CoreVideo
import CReelDeps
import Foundation
import ReelEngine

/// Per-session VUI color override allowing host apps to correct missing or mistagged DVD/fansub metadata.
public struct ColorOverride: Sendable, Hashable {
    public enum Primaries: String, Sendable, Hashable, CaseIterable {
        case bt709 = "bt709"
        case bt2020 = "bt2020"
        case displayP3 = "smpte432"
        case dciP3 = "smpte431"
        case bt470bg = "bt470bg"
        case smpte170m = "smpte170m"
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

    public enum Transfer: String, Sendable, Hashable, CaseIterable {
        case bt709 = "bt709"
        case smpte170m = "smpte170m"
        case srgb = "iec61966-2-1"
        case linear = "linear"
        case gamma22 = "bt470m"
        case pq = "smpte2084"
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

    public enum Matrix: String, Sendable, Hashable, CaseIterable {
        case bt709 = "bt709"
        case bt601 = "smpte170m"
        case bt470bg = "bt470bg"
        case bt2020 = "bt2020nc"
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

    public var primaries: Primaries?
    public var transfer: Transfer?
    public var matrix: Matrix?
    public var range: ColorMetadata.Range?

    public init(
        primaries: Primaries? = nil,
        transfer: Transfer? = nil,
        matrix: Matrix? = nil,
        range: ColorMetadata.Range? = nil
    ) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.range = range
    }

    public var isEmpty: Bool {
        primaries == nil && transfer == nil && matrix == nil && range == nil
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
            chromaLocation: chromaLocation,
            bitDepth: bitDepth,
            masteringDisplay: masteringDisplay,
            contentLightLevel: contentLightLevel,
            dolbyVision: override.transfer != nil ? nil : dolbyVision
        )
    }

    var isHDRTransfer: Bool {
        transferFunction == "smpte2084" || transferFunction == "arib-std-b67"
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
