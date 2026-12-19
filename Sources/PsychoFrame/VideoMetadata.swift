import CoreVideo
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// A size in whole pixels.
public struct VideoSize: Sendable, Hashable, Codable {
    /// Width in pixels.
    public let width: Int
    /// Height in pixels.
    public let height: Int

    /// Creates a size.
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// Canonical YCbCr color matrix classification for auditing `.ass` `YCbCr Matrix` header mismatches.
public enum YCbCrMatrixKind: String, Sendable, Hashable, CaseIterable {
    /// BT.601 (SD).
    case bt601 = "BT.601"
    /// BT.709 (HD).
    case bt709 = "BT.709"
    /// BT.2020 (UHD).
    case bt2020 = "BT.2020"
    /// SMPTE 240M.
    case smpte240m = "SMPTE 240M"
    /// FCC (NTSC 1953).
    case fcc = "FCC"
    /// No matrix tag.
    case unspecified = "Unspecified"

    /// Classifies an FFmpeg matrix name such as `"bt709"` or `"bt2020nc"`.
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

/// Location of a chroma sample relative to luma, using FFmpeg names.
public enum ChromaLocation: String, Sendable, Hashable, Codable {
    /// No siting information.
    case unspecified
    /// Left, vertically centered.
    case left
    /// Centered on both axes.
    case center
    /// Top left.
    case topLeft = "topleft"
    /// Top, horizontally centered.
    case top
    /// Bottom left.
    case bottomLeft = "bottomleft"
    /// Bottom, horizontally centered.
    case bottom
}

/// Coding and presentation order of fields.
public enum VideoFieldOrder: String, Sendable, Hashable, Codable {
    /// No field order signaled.
    case unknown
    /// Progressive frames.
    case progressive
    /// Top field coded and displayed first.
    case topCodedFirst
    /// Bottom field coded and displayed first.
    case bottomCodedFirst
    /// Bottom field coded first, top displayed first.
    case topDisplayedFirst
    /// Top field coded first, bottom displayed first.
    case bottomDisplayedFirst
}

/// Exact horizontal to vertical sample aspect ratio.
public struct RationalSize: Sendable, Hashable, Codable {
    /// Horizontal sample spacing.
    public let numerator: Int
    /// Vertical sample spacing.
    public let denominator: Int

    /// Creates a RationalSize value.
    public init(
        numerator: Int,
        denominator: Int
    ) {
        self.numerator = numerator
        self.denominator = denominator
    }
}

/// Display orientation applied after cropping.
public struct DisplayTransform: Sendable, Hashable, Codable {
    /// Clockwise rotation in degrees.
    public let rotationDegrees: Double
    /// Mirror horizontally before rotation.
    public let flipHorizontal: Bool
    /// Mirror vertically before rotation.
    public let flipVertical: Bool

    /// Creates a DisplayTransform value.
    public init(
        rotationDegrees: Double = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false
    ) {
        self.rotationDegrees = rotationDegrees
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
    }
}

/// Integer region in coded pixels, measured from the upper left.
public struct VideoCropRect: Sendable, Hashable, Codable {
    /// Horizontal origin.
    public let x: Int
    /// Vertical origin.
    public let y: Int
    /// Region width.
    public let width: Int
    /// Region height.
    public let height: Int

    /// Creates a VideoCropRect value.
    public init(
        x: Int,
        y: Int,
        width: Int,
        height: Int
    ) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Colorimetry of a stream or frame, with HDR static metadata and Dolby Vision configuration.
public struct ColorMetadata: Sendable, Hashable, Codable {
    /// Quantization range of the YCbCr samples.
    public enum Range: String, Sendable, Hashable, Codable {
        /// Full range (0 to 255 in 8-bit).
        case full
        /// Limited (video) range (16 to 235 in 8-bit).
        case limited
        /// No range flag.
        case unspecified
    }

    /// Names follow FFmpeg's color and chroma location descriptors.
    public let primaries: String?
    /// Transfer characteristic name, such as `"bt709"`, `"smpte2084"` or `"arib-std-b67"`.
    public let transferFunction: String?
    /// YCbCr matrix name, such as `"bt709"` or `"bt2020nc"`.
    public let yCbCrMatrix: String?
    /// Quantization range.
    public let range: Range
    /// Chroma sample location name, such as `"left"` or `"topleft"`, when tagged.
    public let chromaLocation: String?
    /// Typed siting when recognized. The original name remains in `chromaLocation`.
    public var chromaSiting: ChromaLocation {
        chromaLocation.flatMap { ChromaLocation(rawValue: $0.lowercased()) } ?? .unspecified
    }
    /// Field order signaled for this sample.
    public let fieldOrder: VideoFieldOrder
    /// Width to height ratio of one sample.
    public let sampleAspectRatio: RationalSize?
    /// Container orientation, before any processing.
    public let displayTransform: DisplayTransform?
    /// Visible region in coded pixels.
    public let containerCropRect: VideoCropRect?
    /// Bits per component.
    public let bitDepth: Int
    /// SMPTE ST 2086 mastering display metadata, when present.
    public let masteringDisplay: MasteringDisplay?
    /// MaxCLL and MaxFALL content light levels, when present.
    public let contentLightLevel: ContentLightLevel?
    /// Dolby Vision decoder configuration record, when present.
    public let dolbyVision: DolbyVisionConfig?

    /// Creates color metadata. Names follow FFmpeg's descriptors.
    public init(
        primaries: String? = nil,
        transferFunction: String? = nil,
        yCbCrMatrix: String? = nil,
        range: Range = .unspecified,
        chromaLocation: String? = nil,
        bitDepth: Int = 8,
        masteringDisplay: MasteringDisplay? = nil,
        contentLightLevel: ContentLightLevel? = nil,
        dolbyVision: DolbyVisionConfig? = nil,
        fieldOrder: VideoFieldOrder = .unknown,
        sampleAspectRatio: RationalSize? = nil,
        displayTransform: DisplayTransform? = nil,
        containerCropRect: VideoCropRect? = nil
    ) {
        self.primaries = primaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.range = range
        self.chromaLocation = chromaLocation
        self.fieldOrder = fieldOrder
        self.sampleAspectRatio = sampleAspectRatio
        self.displayTransform = displayTransform
        self.containerCropRect = containerCropRect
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
        fieldOrder = .unknown
        sampleAspectRatio = nil
        displayTransform = nil
        containerCropRect = nil
        bitDepth = depth
        masteringDisplay = info.mastering
        contentLightLevel = info.contentLight
        self.dolbyVision = dolbyVision
    }

    /// Whether the transfer characteristic explicitly signals SMPTE ST 2084.
    public var isPQ: Bool { transferFunction == "smpte2084" }

    /// Whether the transfer characteristic explicitly signals ARIB STD-B67.
    public var isHLG: Bool { transferFunction == "arib-std-b67" }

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
    /// Presentation time of the frame.
    public let pts: RationalTime
    /// Frame duration, when known.
    public let duration: RationalTime?
    /// Seek generation that produced the frame.
    public let generation: UInt64
    /// True when the decoder flagged the frame interlaced.
    public let interlaced: Bool
    /// True when the top field is first in time.
    public let topFieldFirst: Bool
    /// Field order of the stream.
    public let fieldOrder: FieldOrder
    /// FFmpeg's extra field count and picture type. VideoToolbox does not expose these.
    public let repeatPict: Int?
    /// Picture type letter from FFmpeg (`"I"`, `"P"` or `"B"`), when known.
    public let pictureType: String?
    /// True for a keyframe.
    public let isKeyframe: Bool
    /// Effective colorimetry of the frame.
    public let color: ColorMetadata

    /// True when the source frame or stream is flagged interlaced (hosts can suggest enabling deinterlacing).
    public var isSourceInterlaced: Bool {
        interlaced || fieldOrder != .progressive
    }
}

/// The active decode pipeline (requires ``PsychoFrameCapability/pipelineTelemetry``).
public struct ActivePipelineInfo: Sendable, Hashable {
    /// Decoder name: the libavcodec codec name for software decode, or `"VideoToolbox (<codec>)"`.
    public let decoderName: String
    /// True when VideoToolbox decodes the stream.
    public let isHardwareAccelerated: Bool
    /// Coded frame size in pixels.
    public let codedSize: VideoSize
    /// Core Video FourCC of the buffer accepted by the renderer.
    public let pixelFormat: OSType
    /// Short colorimetry summary (primaries, transfer, matrix, range and bit depth).
    public let colorSpaceSummary: String
    /// Decode failures, decoder drops and failed enqueues, excluding seeks and flushes.
    public internal(set) var droppedFrames: Int
}

/// Live opt-in playback telemetry populated only when `.pipelineTelemetry` is enabled.
public struct PlaybackDiagnostics: Sendable, Hashable {
    /// Frames dropped since the media opened.
    public var droppedFrameCount: Int
    /// Decode time of the most recent frame, in milliseconds.
    public var lastDecodeTimeMs: Double
    /// Measured presentation rate, in frames per second.
    public var effectiveFPS: Double
    /// Audio and video clock offset, in milliseconds.
    public var avSyncOffsetMs: Double

    /// Creates a diagnostics value.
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
