import Foundation
import ReelCore
import ReelEngine

/// A local media source: either a regular media file or a 1-based DVD `VIDEO_TS` title.
/// Opening and probing regular files never enumerate the parent directory.
public enum MediaSource: Sendable, Hashable {
    case file(URL)
    case dvdTitle(folderURL: URL, titleIndex: Int, angle: Int = 1)

    var isDVDTitle: Bool {
        if case .dvdTitle = self { return true }
        return false
    }

    var url: URL {
        get throws {
            switch self {
            case .file(let url):
                guard url.isFileURL else { throw EngineError.openFailed("A local file URL is required") }
                return url
            case .dvdTitle(let folderURL, _, _):
                guard folderURL.isFileURL else { throw PsychoFrameError.invalidDVDFolder("A local file URL is required.") }
                return folderURL
            }
        }
    }

    var displayFileName: String {
        switch self {
        case .file(let url):
            return url.lastPathComponent
        case .dvdTitle(let folderURL, let titleIndex, _):
            return "\(folderURL.lastPathComponent)-title-\(titleIndex)"
        }
    }

    func resolveOpenTarget(
        dvdCSSLibraryPath: URL? = nil,
        preindex: Bool = true,
        trim: Bool = true
    ) throws -> (url: URL, inputFormat: InputFormatOptions?) {
        switch self {
        case .file(let url):
            guard url.isFileURL else { throw EngineError.openFailed("A local file URL is required") }
            return (url, nil)
        case .dvdTitle(let folderURL, let titleIndex, let angle):
            let spec = try DVDProviderRegistry.provider().prepareTitleOpen(
                folderURL: folderURL,
                titleIndex: titleIndex,
                angle: angle,
                chapterRange: nil,
                preindex: preindex,
                trim: trim,
                dvdCSSLibraryPath: dvdCSSLibraryPath
            )
            return (spec.resolvedFolder.openPathURL, spec.inputFormat)
        }
    }

    func openEngineReader(
        preferredVideoStream: Int? = nil,
        interrupt: ReadInterrupt? = nil,
        trackLog: Bool = false,
        dvdCSSLibraryPath: URL? = nil,
        preindex: Bool = true,
        trim: Bool = true
    ) throws -> ReelEngine.MediaSource {
        let resolved = try resolveOpenTarget(
            dvdCSSLibraryPath: dvdCSSLibraryPath,
            preindex: preindex,
            trim: trim
        )
        return try ReelEngine.MediaSource(
            url: resolved.url,
            preferredVideoStream: preferredVideoStream,
            interrupt: interrupt,
            trackLog: trackLog,
            inputFormat: resolved.inputFormat
        )
    }
}

public struct PixelCrop: Sendable, Hashable {
    public let top: Int
    public let bottom: Int
    public let left: Int
    public let right: Int

    public init(top: Int, bottom: Int, left: Int, right: Int) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public static let zero = PixelCrop(top: 0, bottom: 0, left: 0, right: 0)
}

public struct MediaChapter: Sendable, Hashable {
    public let id: Int64
    public let title: String?
    public let start: RationalTime
    public let end: RationalTime?
}

public struct MediaTrack: Sendable, Hashable {
    public let streamIndex: Int
    public let languageCode: String?
    public let title: String?
    public let codec: String
    public let channelLayout: String?
    public let channels: Int?
    public let sampleRate: Int?
    public let isForced: Bool
    public let isDefault: Bool
    public let isHearingImpaired: Bool
    public let timebase: Rational

    init(_ stream: StreamInfo) {
        streamIndex = stream.index
        languageCode = stream.language
        title = stream.title
        codec = stream.codec
        channelLayout = stream.audio?.channelLayout
        channels = stream.audio?.channels
        sampleRate = stream.audio?.sampleRate
        isForced = stream.isForced
        isDefault = stream.isDefault
        isHearingImpaired = stream.isHearingImpaired
        timebase = stream.timeBase
    }
}

/// The primary video stream (or primary audio stream in an audio-only file) and container metadata.
public struct MediaProbeResult: Sendable, Hashable {
    public let formatName: String
    public let streamIndex: Int
    public let codedSize: VideoSize?
    /// Square-pixel dimensions after crop, sample aspect and display matrix rotation.
    public let displaySize: VideoSize?
    public let sampleAspectRatio: Rational?
    public let displayAspectRatio: Rational?
    public let pixelCrop: PixelCrop
    public let timebase: Rational
    public let nominalFrameRate: Rational?
    public let averageFrameRate: Rational?
    public let startTime: RationalTime?
    public let duration: RationalTime?
    public let estimatedFrameCount: Int64?
    public let codecName: String
    public let pixelFormat: String?
    public let bitDepth: Int?
    public let color: ColorMetadata?
    public let dolbyVision: DolbyVisionConfig?
    public let fieldOrder: FieldOrder
    public let chapters: [MediaChapter]
    public let audioTracks: [MediaTrack]
    public let subtitleTracks: [MediaTrack]

    /// True when the probed video stream reports an interlaced field order.
    public var isSourceInterlaced: Bool {
        fieldOrder != .progressive
    }

    /// Classified dynamic range (SDR, HDR10 PQ, HLG, or Dolby Vision).
    public var dynamicRange: DynamicRange {
        if let color { return color.dynamicRange }
        if let dolbyVision { return .dolbyVision(dolbyVision) }
        return .sdr
    }

    /// Fallback base layer when Dolby Vision metadata is present (e.g. Profile 8.1 -> `.hdr10`, 8.4 -> `.hlg`).
    public var dolbyVisionFallbackBase: DolbyVisionBase? {
        dolbyVision.map(DolbyVisionPolicy.base(for:))
    }
}
