import CoreVideo
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

public struct VideoSize: Sendable, Hashable {
    public let width: Int
    public let height: Int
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
    /// FFmpeg's extra field count and picture type. VideoToolbox does not expose these.
    public let repeatPict: Int?
    public let pictureType: String?
    public let isKeyframe: Bool
    public let color: ColorMetadata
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
