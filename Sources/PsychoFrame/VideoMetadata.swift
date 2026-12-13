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

    public init(
        primaries: String? = nil,
        transferFunction: String? = nil,
        yCbCrMatrix: String? = nil,
        range: Range = .unspecified,
        chromaLocation: String? = nil,
        bitDepth: Int = 8,
        masteringDisplay: MasteringDisplay? = nil,
        contentLightLevel: ContentLightLevel? = nil
    ) {
        self.primaries = primaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.range = range
        self.chromaLocation = chromaLocation
        self.bitDepth = bitDepth
        self.masteringDisplay = masteringDisplay
        self.contentLightLevel = contentLightLevel
    }

    init(_ color: VideoColor, chroma: AVChromaLocation, depth: Int) {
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
