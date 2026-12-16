import Foundation
import ReelCore
import ReelEngine

/// A local media file, a 1-based DVD title from a folder or UDF ISO image, or a Blu-ray playlist
/// from a decrypted BDMV folder. Opening and probing regular files never enumerate the parent directory.
public enum MediaSource: Sendable, Hashable {
    /// A local media file (file URL).
    case file(URL)
    /// A 1-based DVD title and angle from a `VIDEO_TS` folder, disc root or UDF `.iso` image
    /// (requires the GPL build flavor).
    case dvdTitle(folderURL: URL, titleIndex: Int, angle: Int = 1)
    /// `folderURL` is a disc root containing `BDMV/`, the `BDMV` folder, or a `.mpls` file.
    case bdmvPlaylist(folderURL: URL, playlistID: Int, angle: Int = 1)

    var isDVDTitle: Bool {
        if case .dvdTitle = self { return true }
        return false
    }

    var isBDMVPlaylist: Bool {
        if case .bdmvPlaylist = self { return true }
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
            case .bdmvPlaylist(let folderURL, _, _):
                guard folderURL.isFileURL else { throw PsychoFrameError.invalidBDMVFolder("A local file URL is required.") }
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
        case .bdmvPlaylist(let folderURL, let playlistID, _):
            return "\(BDMVFolderResolver.discName(folderURL))-playlist-\(String(format: "%05d", playlistID))"
        }
    }

    /// Directory enumeration, IFO reads and native library discovery must stay off the UI actor.
    @concurrent
    func playbackTarget(
        catalog: DVDCatalog?, bdmvCatalog: BDMVCatalog? = nil, dvdCSSLibraryPath: URL?
    ) async throws -> (url: URL, inputFormat: InputFormatOptions?) {
        try Task.checkCancellation()
        if case .dvdTitle(let url, let title, let angle) = self, let catalog,
           catalog.rootURL.isFileURL, url.standardizedFileURL == catalog.rootURL {
            let spec = try GPLDVDSourceProvider.titleOpenSpec(catalog, titleIndex: title, angle: angle)
            return (spec.resolvedFolder.openPathURL, spec.inputFormat)
        }
        if case .bdmvPlaylist(let url, let playlistID, let angle) = self {
            return try BDMVProviderRegistry.provider.openTarget(
                folderURL: url, playlistID: playlistID, angle: angle, catalog: bdmvCatalog
            )
        }
        return try resolveOpenTarget(dvdCSSLibraryPath: dvdCSSLibraryPath)
    }

    func resolveOpenTarget(
        dvdCSSLibraryPath: URL? = nil,
        preindex: Bool = false,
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
        case .bdmvPlaylist(let folderURL, let playlistID, let angle):
            return try BDMVProviderRegistry.provider.openTarget(folderURL: folderURL, playlistID: playlistID, angle: angle, catalog: nil)
        }
    }

    func openEngineReader(
        preferredVideoStream: Int? = nil,
        interrupt: ReadInterrupt? = nil,
        trackLog: Bool = false,
        dvdCSSLibraryPath: URL? = nil,
        preindex: Bool = false,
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

/// Container crop insets in coded pixels, such as Matroska `PixelCrop` elements.
public struct PixelCrop: Sendable, Hashable {
    /// Rows removed from the top.
    public let top: Int
    /// Rows removed from the bottom.
    public let bottom: Int
    /// Columns removed from the left.
    public let left: Int
    /// Columns removed from the right.
    public let right: Int

    /// Creates crop insets.
    public init(top: Int, bottom: Int, left: Int, right: Int) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    /// No crop.
    public static let zero = PixelCrop(top: 0, bottom: 0, left: 0, right: 0)
}

/// One container chapter.
public struct MediaChapter: Sendable, Hashable {
    /// Container chapter ID.
    public let id: Int64
    /// Chapter title, when present.
    public let title: String?
    /// Chapter start.
    public let start: RationalTime
    /// Chapter end, when known.
    public let end: RationalTime?
}

/// The same stream metadata is available during playback and in a standalone probe.
public typealias TrackInfo = MediaTrack

/// Audio and subtitle track lists in the same shape as ``MediaProbeResult``.
extension MediaInfo {
    /// Audio tracks of the open media, in container order.
    public var audioTracks: [TrackInfo] { streams(of: .audio).map(TrackInfo.init) }
    /// Subtitle tracks of the open media, in container order.
    public var subtitleTracks: [TrackInfo] { streams(of: .subtitle).map(TrackInfo.init) }
}

/// One audio or subtitle stream.
public struct MediaTrack: Sendable, Hashable {
    /// Absolute container stream index.
    public let streamIndex: Int
    /// Language tag from the container, when present.
    public let languageCode: String?
    /// Track title from the container, when present.
    public let title: String?
    /// FFmpeg codec name, such as `"aac"`, `"ass"` or `"hdmv_pgs_subtitle"`.
    public let codec: String
    /// Audio channel layout description, nil for subtitles.
    public let channelLayout: String?
    /// Audio channel count, nil for subtitles.
    public let channels: Int?
    /// Audio sample rate in hertz, nil for subtitles.
    public let sampleRate: Int?
    /// True when the container flags the track forced.
    public let isForced: Bool
    /// True when the container flags the track default.
    public let isDefault: Bool
    /// True when the container flags the track for the hearing impaired.
    public let isHearingImpaired: Bool
    /// Stream time base.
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
    /// FFmpeg container format name, such as `"matroska,webm"` or `"mov,mp4,m4a,3gp,3g2,mj2"`.
    public let formatName: String
    /// Absolute index of the probed stream.
    public let streamIndex: Int
    /// Coded frame size in pixels, nil for audio-only files.
    public let codedSize: VideoSize?
    /// Square-pixel dimensions after crop, sample aspect and display matrix rotation.
    public let displaySize: VideoSize?
    /// Sample (pixel) aspect ratio, when known.
    public let sampleAspectRatio: Rational?
    /// Display aspect ratio, when known.
    public let displayAspectRatio: Rational?
    /// Container crop insets, ``PixelCrop/zero`` when none.
    public let pixelCrop: PixelCrop
    /// Stream time base.
    public let timebase: Rational
    /// Nominal (real base) frame rate, when known.
    public let nominalFrameRate: Rational?
    /// Average frame rate, when known.
    public let averageFrameRate: Rational?
    /// First timestamp of the stream, when known.
    public let startTime: RationalTime?
    /// Stream or container duration, when known.
    public let duration: RationalTime?
    /// Frame count from the container or duration, when known.
    public let estimatedFrameCount: Int64?
    /// FFmpeg codec name, such as `"h264"` or `"hevc"`.
    public let codecName: String
    /// FFmpeg pixel format name, such as `"yuv420p10le"`.
    public let pixelFormat: String?
    /// Bits per component, when known.
    public let bitDepth: Int?
    /// Stream colorimetry, including HDR static metadata.
    public let color: ColorMetadata?
    /// Dolby Vision configuration record, when present.
    public let dolbyVision: DolbyVisionConfig?
    /// Field order from the codec parameters.
    public let fieldOrder: FieldOrder
    /// Container chapters.
    public let chapters: [MediaChapter]
    /// Audio tracks in container order.
    public let audioTracks: [MediaTrack]
    /// Subtitle tracks in container order.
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
