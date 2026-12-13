import CoreVideo
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

public struct VideoSize: Sendable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// Canonical YCbCr color matrix classification for auditing `.ass` `YCbCr Matrix` header mismatches.
public enum YCbCrMatrixKind: String, Sendable, Hashable, CaseIterable {
    case bt601 = "BT.601"
    case bt709 = "BT.709"
    case bt2020 = "BT.2020"
    case smpte240m = "SMPTE 240M"
    case fcc = "FCC"
    case unspecified = "Unspecified"

    public init(ffmpegMatrixName name: String?) {
        switch name?.lowercased() {
        case "bt709":
            self = .bt709
        case "smpte170m", "bt470bg", "bt601", "itu601":
            self = .bt601
        case "bt2020nc", "bt2020c", "bt2020":
            self = .bt2020
        case "smpte240m":
            self = .smpte240m
        case "fcc":
            self = .fcc
        default:
            self = .unspecified
        }
    }
}

public struct ColorMetadata: Sendable, Hashable {
    public enum Range: String, Sendable, Hashable {
        case full, limited, unspecified
    }

    /// Names follow FFmpeg's color and chroma location descriptors.
    public let primaries: String?
    public let transferFunction: String?
    public let yCbCrMatrix: String?
    public let range: Range
    public let chromaLocation: String?
    public let bitDepth: Int
    public let masteringDisplay: MasteringDisplay?
    public let contentLightLevel: ContentLightLevel?
    public let dolbyVision: DolbyVisionConfig?

    public init(
        primaries: String? = nil,
        transferFunction: String? = nil,
        yCbCrMatrix: String? = nil,
        range: Range = .unspecified,
        chromaLocation: String? = nil,
        bitDepth: Int = 8,
        masteringDisplay: MasteringDisplay? = nil,
        contentLightLevel: ContentLightLevel? = nil,
        dolbyVision: DolbyVisionConfig? = nil
    ) {
        self.primaries = primaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.range = range
        self.chromaLocation = chromaLocation
        self.bitDepth = bitDepth
        self.masteringDisplay = masteringDisplay
        self.contentLightLevel = contentLightLevel
        self.dolbyVision = dolbyVision
    }

    init(_ color: VideoColor, chroma: AVChromaLocation, depth: Int, dolbyVision: DolbyVisionConfig? = nil) {
        let info = color.info
        primaries = info.primaries
        transferFunction = info.transfer
        yCbCrMatrix = info.matrix
        range = switch color.range {
        case AVCOL_RANGE_JPEG: .full
        case AVCOL_RANGE_MPEG: .limited
        default: .unspecified
        }
        chromaLocation = chroma == AVCHROMA_LOC_UNSPECIFIED ? nil : av_chroma_location_name(chroma).map { String(cString: $0) }
        bitDepth = depth
        masteringDisplay = info.mastering
        contentLightLevel = info.contentLight
        self.dolbyVision = dolbyVision
    }

    /// Classified dynamic range (SDR, HDR10 PQ, HLG, or Dolby Vision with Profile 8 fallback policy).
    public var dynamicRange: DynamicRange {
        let info = ColorInfo(
            primaries: primaries,
            transfer: transferFunction,
            matrix: yCbCrMatrix,
            fullRange: range == .full,
            hasHDRMetadata: masteringDisplay != nil || contentLightLevel != nil,
            mastering: masteringDisplay,
            contentLight: contentLightLevel
        )
        return DynamicRange.classify(color: info, dolbyVision: dolbyVision)
    }

    /// True when the video signal is HDR10 (PQ), HLG, or Dolby Vision with an HDR base layer.
    public var isHDR: Bool {
        dynamicRange.isHDR
    }

    /// Effective fallback base layer when Dolby Vision configuration is present (e.g. Profile 8.1 -> `.hdr10`, 8.4 -> `.hlg`).
    public var dolbyVisionFallbackBase: DolbyVisionBase? {
        dolbyVision.map(DolbyVisionPolicy.base(for:))
    }

    /// Explicit canonical YCbCr matrix reported by the stream or frame VUI tags.
    public var yCbCrMatrixKind: YCbCrMatrixKind {
        YCbCrMatrixKind(ffmpegMatrixName: yCbCrMatrix)
    }

    /// Effective YCbCr matrix resolving unspecified streams using the SD/HD heuristic (BT.601 vs BT.709).
    public func resolvedYCbCrMatrixKind(width: Int, height: Int) -> YCbCrMatrixKind {
        let explicit = yCbCrMatrixKind
        guard explicit == .unspecified else { return explicit }
        return VideoColor.isStandardDefinition(width: width, height: height) ? .bt601 : .bt709
    }

    /// Expected ASS `YCbCr Matrix` header string (e.g. `"TV.709"`, `"TV.601"`, `"TV.2020"`) for mismatch auditing.
    public func expectedASSYCbCrMatrixHeader(width: Int, height: Int) -> String {
        let prefix = range == .full ? "PC" : "TV"
        switch resolvedYCbCrMatrixKind(width: width, height: height) {
        case .bt601: return "\(prefix).601"
        case .bt709: return "\(prefix).709"
        case .bt2020: return "\(prefix).2020"
        case .smpte240m: return "\(prefix).240M"
        case .fcc: return "\(prefix).FCC"
        case .unspecified: return "\(prefix).709"
        }
    }

    var summary: String {
        [primaries, transferFunction, yCbCrMatrix, range.rawValue, "\(bitDepth)-bit"].compactMap { $0 }.joined(separator: " / ")
    }
}

/// Source picture properties, delivered in display order even when the decoder reorders packets.
public struct FrameMetadata: Sendable, Hashable {
    public let pts: RationalTime
    public let duration: RationalTime?
    public let generation: UInt64
    public let interlaced: Bool
    public let topFieldFirst: Bool
    public let fieldOrder: FieldOrder
    /// FFmpeg's extra field count and picture type. VideoToolbox does not expose these.
    public let repeatPict: Int?
    public let pictureType: String?
    public let isKeyframe: Bool
    public let color: ColorMetadata

    /// True when the source frame or stream is flagged interlaced (hosts can suggest enabling deinterlacing).
    public var isSourceInterlaced: Bool {
        interlaced || fieldOrder != .progressive
    }
}

public struct ActivePipelineInfo: Sendable, Hashable {
    public let decoderName: String
    public let isHardwareAccelerated: Bool
    public let codedSize: VideoSize
    /// Core Video FourCC of the buffer accepted by the renderer.
    public let pixelFormat: OSType
    public let colorSpaceSummary: String
    /// Decode failures, decoder drops and failed enqueues, excluding seeks and flushes.
    public internal(set) var droppedFrames: Int
}

/// Live opt-in playback telemetry populated only when `.pipelineTelemetry` is enabled.
public struct PlaybackDiagnostics: Sendable, Hashable {
    public var droppedFrameCount: Int
    public var lastDecodeTimeMs: Double
    public var effectiveFPS: Double
    public var avSyncOffsetMs: Double

    public init(
        droppedFrameCount: Int = 0,
        lastDecodeTimeMs: Double = 0,
        effectiveFPS: Double = 0,
        avSyncOffsetMs: Double = 0
    ) {
        self.droppedFrameCount = droppedFrameCount
        self.lastDecodeTimeMs = lastDecodeTimeMs
        self.effectiveFPS = effectiveFPS
        self.avSyncOffsetMs = avSyncOffsetMs
    }
}
