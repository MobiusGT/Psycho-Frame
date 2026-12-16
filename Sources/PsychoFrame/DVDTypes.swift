import CoreGraphics
import Foundation
import ReelCore

/// Typed errors surfaced by Psycho Frame features such as DVD `VIDEO_TS` and Blu-ray `BDMV`
/// cataloging, playback, probing, and lossless export.
public enum PsychoFrameError: Error, Sendable, Hashable, LocalizedError {
    /// DVD `VIDEO_TS` cataloging, playback, probing, and export require the GPL build flavor.
    case dvdUnsupportedInBuildFlavor
    /// The supplied URL does not resolve to a valid DVD-Video folder or UDF image.
    case invalidDVDFolder(String)
    /// The disc or title is CSS-encrypted and no user-installed `libdvdcss` library was available.
    case dvdEncryptedRequiresCSS(String)
    /// The requested 1-based DVD title index does not exist on the disc.
    case dvdTitleOutOfRange(requested: Int, available: Int)
    /// The requested 1-based DVD angle index does not exist for the selected title.
    case dvdAngleOutOfRange(requested: Int, available: Int)
    /// The requested 1-based chapter range is invalid for the selected title.
    case dvdChapterRangeInvalid(requested: ClosedRange<Int>, available: Int)
    /// Parsing DVD IFO structures or opening the title failed.
    case dvdReadFailed(String)
    /// The URL is not a disc root with `BDMV/`, a `BDMV` folder or a `.mpls` playlist.
    case invalidBDMVFolder(String)
    /// No playable `.mpls` with this number exists in the folder.
    case bdmvPlaylistNotFound(Int)
    /// A clip is AACS or BD+ scrambled. Only decrypted BDMV folders can be read.
    case encryptedBDMV(String)
    /// The requested 1-based angle does not exist in the playlist.
    case bdmvAngleOutOfRange(requested: Int, available: Int)
    /// The requested 1-based chapter range is invalid for the playlist.
    case bdmvChapterRangeInvalid(requested: ClosedRange<Int>, available: Int)
    /// Parsing `.mpls` or `.clpi` structures or reading a clip failed.
    case bdmvReadFailed(String)

    /// A readable description of the error for display.
    public var errorDescription: String? {
        switch self {
        case .dvdUnsupportedInBuildFlavor:
            return "DVD VIDEO_TS support requires the GPL build flavor of PsychoFrameDeps."
        case .invalidDVDFolder(let detail):
            return "Invalid DVD-Video source: \(detail)"
        case .dvdEncryptedRequiresCSS(let detail):
            return "CSS-encrypted DVD cannot be decrypted without user-installed libdvdcss: \(detail)"
        case .dvdTitleOutOfRange(let requested, let available):
            return "DVD title \(requested) is out of range (disc has \(available) title\(available == 1 ? "" : "s"))."
        case .dvdAngleOutOfRange(let requested, let available):
            return "DVD angle \(requested) is out of range (title has \(available) angle\(available == 1 ? "" : "s"))."
        case .dvdChapterRangeInvalid(let requested, let available):
            return "DVD chapter range \(requested.lowerBound)...\(requested.upperBound) is invalid (title has \(available) chapter\(available == 1 ? "" : "s"))."
        case .dvdReadFailed(let detail):
            return "Failed to read DVD structure: \(detail)"
        case .invalidBDMVFolder(let detail):
            return "Invalid Blu-ray BDMV source: \(detail)"
        case .bdmvPlaylistNotFound(let playlistID):
            return "Blu-ray playlist \(String(format: "%05d", playlistID)).mpls was not found or has no playable clips."
        case .encryptedBDMV(let detail):
            return "Encrypted Blu-ray clip (\(detail)). Decrypted BDMV folders are required."
        case .bdmvAngleOutOfRange(let requested, let available):
            return "Blu-ray angle \(requested) is out of range (playlist has \(available) angle\(available == 1 ? "" : "s"))."
        case .bdmvChapterRangeInvalid(let requested, let available):
            return "Blu-ray chapter range \(requested.lowerBound)...\(requested.upperBound) is invalid (playlist has \(available) chapter\(available == 1 ? "" : "s"))."
        case .bdmvReadFailed(let detail):
            return "Failed to read Blu-ray structure: \(detail)"
        }
    }
}

/// Broadcast video standard reported by a DVD Video Title Set (`VTS_XX_0.IFO`).
public enum DVDVideoStandard: String, Sendable, Hashable, CaseIterable {
    /// 525-line NTSC (29.97 fps).
    case ntsc
    /// 625-line PAL (25 fps).
    case pal
}

/// Runtime availability of an optional, user-installed `libdvdcss` dynamic library.
/// Psycho Frame never bundles or downloads `libdvdcss`.
public struct DVDCSSStatus: Sendable, Hashable {
    /// True when a user-installed `libdvdcss` library can be loaded.
    public let available: Bool
    /// Location of the loadable `libdvdcss` library, when found.
    public let libraryURL: URL?

    /// Creates a status value.
    public init(available: Bool, libraryURL: URL? = nil) {
        self.available = available
        self.libraryURL = libraryURL
    }
}

/// One chapter (Part-of-Title / PTT) within a DVD title, timed in exact 90 kHz DVD ticks.
public struct DVDChapterInfo: Sendable, Hashable, Identifiable {
    /// 1-based chapter index within the title.
    public let index: Int
    /// Chapter start, relative to the title start, in 90 kHz ticks.
    public let startTime: RationalTime
    /// Chapter length in 90 kHz ticks.
    public let duration: RationalTime

    /// The chapter ``index``.
    public var id: Int { index }

    /// Creates a chapter.
    public init(index: Int, startTime: RationalTime, duration: RationalTime) {
        self.index = index
        self.startTime = startTime
        self.duration = duration
    }
}

/// One active audio or subpicture track declared by a DVD title's PGC and VTS IFO headers.
public struct DVDTrackInfo: Sendable, Hashable, Identifiable {
    /// 0-based active track index within this title's audio or subtitle track list.
    public let streamIndex: Int
    /// MPEG-PS stream startcode / ID (e.g. `0x80` for AC-3 #0, `0x20` for VobSub #0).
    public let streamID: Int
    /// Canonical FFmpeg codec name (`"ac3"`, `"mp2"`, `"pcm_dvd"`, `"dts"`, `"dvd_subtitle"`).
    public let codec: String
    /// 2-letter lowercase ISO 639-1 language code when present in the IFO, else `nil`.
    public let languageCode: String?
    /// Audio channel count (`1`...`8`), or `nil` for subtitle tracks.
    public let channelCount: Int?
    /// Audio sample rate in Hz (`48000` or `96000`), or `nil` for subtitle tracks.
    public let sampleRate: Int?
    /// True when the IFO marks the track forced (for example DVD subpicture `code_extension == 9`).
    public let isForced: Bool

    /// The track ``streamIndex``.
    public var id: Int { streamIndex }

    /// Creates a track description.
    public init(
        streamIndex: Int,
        streamID: Int,
        codec: String,
        languageCode: String?,
        channelCount: Int? = nil,
        sampleRate: Int? = nil,
        isForced: Bool = false
    ) {
        self.streamIndex = streamIndex
        self.streamID = streamID
        self.codec = codec
        self.languageCode = languageCode
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.isForced = isForced
    }
}

/// Metadata for one logical DVD title parsed directly from `VIDEO_TS.IFO` and its `VTS_XX_0.IFO`.
public struct DVDTitleInfo: Sendable, Hashable, Identifiable {
    /// 1-based global title index in `VIDEO_TS.IFO` (`tt_srpt`).
    public let titleIndex: Int
    /// 1-based Video Title Set number (`VTS_XX_0.IFO`).
    public let titleSetNumber: Int
    /// 1-based title number within `VTS_XX_0.IFO`.
    public let vtsTitleNumber: Int
    /// 1-based primary Program Chain (`PGC`) number within the VTS.
    public let pgcNumber: Int
    /// Total title playback duration in exact 90 kHz DVD ticks.
    public let duration: RationalTime
    /// Nominal video frame rate (`30000/1001` for NTSC, `25/1` for PAL).
    public let frameRate: Rational
    /// NTSC or PAL, from the title set's video attributes.
    public let videoStandard: DVDVideoStandard
    /// Coded picture dimensions (e.g. `720x480` NTSC, `720x576` PAL).
    public let codedSize: CGSize
    /// Display aspect ratio (`4/3` or `16/9`).
    public let aspectRatio: Rational
    /// Number of angles available for this title (`>= 1`).
    public let angleCount: Int
    /// Chapters (PTTs) in order.
    public let chapters: [DVDChapterInfo]
    /// Active audio tracks in DVD stream order.
    public let audioTracks: [DVDTrackInfo]
    /// Active subpicture tracks in DVD stream order.
    public let subtitleTracks: [DVDTrackInfo]
    /// True when the title has zero duration or contains only sub-second padding/dummy cells.
    public let isStub: Bool
    /// True when title VOB sectors have CSS PES scrambling bits set and could not be decrypted.
    public let isCSSEncrypted: Bool

    /// The global ``titleIndex``.
    public var id: Int { titleIndex }

    /// Creates a title description.
    public init(
        titleIndex: Int,
        titleSetNumber: Int,
        vtsTitleNumber: Int = 1,
        pgcNumber: Int = 1,
        duration: RationalTime,
        frameRate: Rational,
        videoStandard: DVDVideoStandard,
        codedSize: CGSize,
        aspectRatio: Rational,
        angleCount: Int,
        chapters: [DVDChapterInfo],
        audioTracks: [DVDTrackInfo],
        subtitleTracks: [DVDTrackInfo],
        isStub: Bool = false,
        isCSSEncrypted: Bool = false
    ) {
        self.titleIndex = titleIndex
        self.titleSetNumber = titleSetNumber
        self.vtsTitleNumber = vtsTitleNumber
        self.pgcNumber = pgcNumber
        self.duration = duration
        self.frameRate = frameRate
        self.videoStandard = videoStandard
        self.codedSize = codedSize
        self.aspectRatio = aspectRatio
        self.angleCount = angleCount
        self.chapters = chapters
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.isStub = isStub
        self.isCSSEncrypted = isCSSEncrypted
    }
}

/// Complete title catalog enumerated from a DVD `VIDEO_TS` folder or UDF image via `libdvdread`.
public struct DVDCatalog: Sendable, Hashable {
    /// Resolved disc root directory (or the flat folder itself when `.IFO`/`.VOB` sit at top level).
    /// For an ISO image, both URLs point to the image itself.
    public let rootURL: URL
    /// Resolved directory directly containing `VIDEO_TS.IFO` and `VTS_*.VOB` files.
    public let videoTSURL: URL
    /// Disc volume identifier (UDF/ISO or VMGI text data) when available.
    public let volumeIdentifier: String?
    /// 32-character lowercase hexadecimal MD5 disc ID from `libdvdread` `DVDDiscID`, if available.
    public let discID: String?
    /// True when a user-installed `libdvdcss` runtime library is dynamically loadable.
    public let dvdCSSAvailable: Bool
    /// Resolved path of the user-installed `libdvdcss` dynamic library when available.
    public let dvdCSSLibraryPath: URL?
    /// All titles listed in `VIDEO_TS.IFO` in 1-based title order.
    public let titles: [DVDTitleInfo]

    /// Prefer the longest playable title, keeping disc order for equal durations.
    public var mainTitle: DVDTitleInfo? {
        titles.lazy.filter { !$0.isStub }.max { $0.duration.milliseconds < $1.duration.milliseconds }
    }

    /// Creates a catalog.
    public init(
        rootURL: URL,
        videoTSURL: URL,
        volumeIdentifier: String?,
        discID: String?,
        dvdCSSAvailable: Bool,
        dvdCSSLibraryPath: URL? = nil,
        titles: [DVDTitleInfo]
    ) {
        self.rootURL = rootURL
        self.videoTSURL = videoTSURL
        self.volumeIdentifier = volumeIdentifier
        self.discID = discID
        self.dvdCSSAvailable = dvdCSSAvailable
        self.dvdCSSLibraryPath = dvdCSSLibraryPath
        self.titles = titles
    }
}

/// A resolved drop or Open panel selection. Pass the whole value to `load(_:)`
/// to keep a standalone title set available until the last player closes.
public struct ResolvedMediaSelection: Sendable {
    /// The media to open: a file, a DVD title or a Blu-ray playlist.
    public let source: MediaSource
    /// The DVD catalog when the selection resolved to a DVD.
    public let catalog: DVDCatalog?
    /// The title set of the dropped files when only part of a disc was selected.
    public let preferredTitleSetNumber: Int?
    let staging: DVDStaging?
    /// The Blu-ray catalog when the selection resolved to a BDMV folder or `.mpls` playlist.
    public internal(set) var bdmvCatalog: BDMVCatalog?

    /// The same selection with DVD title `index` chosen. Throws ``PsychoFrameError/dvdTitleOutOfRange(requested:available:)``
    /// when the title does not exist or is a stub.
    public func selectingTitle(_ index: Int) throws -> Self {
        guard let catalog, catalog.titles.contains(where: { $0.id == index && !$0.isStub }) else {
            throw PsychoFrameError.dvdTitleOutOfRange(requested: index, available: catalog?.titles.count ?? 0)
        }
        return Self(source: .dvdTitle(folderURL: catalog.rootURL, titleIndex: index), catalog: catalog,
                    preferredTitleSetNumber: preferredTitleSetNumber, staging: staging)
    }
}
