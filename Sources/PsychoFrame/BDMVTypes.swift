import Foundation
import ReelCore

/// One chapter (an entry mark in the `.mpls` PlayListMark table), timed on the playlist timeline.
public struct BDMVChapterInfo: Sendable, Hashable, Identifiable {
    /// 1-based chapter number within the playlist.
    public let index: Int
    /// 0-based PlayItem the mark points into.
    public let playItemIndex: Int
    /// Start on the playlist timeline (90 kHz, zero at the first PlayItem's in time).
    public let startTime: RationalTime
    /// Chapter length up to the next mark or the playlist end (90 kHz).
    public let duration: RationalTime

    /// The chapter ``index``.
    public var id: Int { index }

    /// Creates a chapter.
    public init(index: Int, playItemIndex: Int, startTime: RationalTime, duration: RationalTime) {
        self.index = index
        self.playItemIndex = playItemIndex
        self.startTime = startTime
        self.duration = duration
    }
}

/// One PlayItem: a clip (`STREAM/<clipID>.m2ts`) and the window of it the playlist plays.
public struct BDMVPlayItemInfo: Sendable, Hashable, Identifiable {
    /// 0-based position in the playlist.
    public let index: Int
    /// Five-digit clip name of angle 1 (`"00001"`).
    public let clipID: String
    /// Clip names per angle, angle 1 first. One entry unless the PlayItem is multi-angle.
    public let angleClipIDs: [String]
    /// In and out times in the clip, 45 kHz as stored in the `.mpls`.
    public let inTime: UInt32
    /// Out time in the clip (45 kHz, exclusive).
    public let outTime: UInt32
    /// Start on the playlist timeline (90 kHz).
    public let startTime: RationalTime
    /// Length of the played window (90 kHz).
    public let duration: RationalTime
    /// `connection_condition`: 1 non-seamless, 5 seamless, 6 seamless without clip boundary change.
    public let connectionCondition: Int
    /// True when the PlayItem offers more than one angle.
    public let isMultiAngle: Bool
    /// The `.m2ts` of each angle, angle 1 first; nil where the file is missing.
    public let angleClipURLs: [URL?]
    /// First presentation time of each angle's clip from its `.clpi` (90 kHz), when readable.
    let clipStartTimes: [Int64?]

    /// The PlayItem ``index``.
    public var id: Int { index }
    /// The `.m2ts` of angle 1, when present.
    public var clipURL: URL? { angleClipURLs.first ?? nil }

    init(
        index: Int, clipID: String, angleClipIDs: [String], inTime: UInt32, outTime: UInt32,
        startTime: RationalTime, duration: RationalTime, connectionCondition: Int, isMultiAngle: Bool,
        angleClipURLs: [URL?], clipStartTimes: [Int64?]
    ) {
        self.index = index
        self.clipID = clipID
        self.angleClipIDs = angleClipIDs
        self.inTime = inTime
        self.outTime = outTime
        self.startTime = startTime
        self.duration = duration
        self.connectionCondition = connectionCondition
        self.isMultiAngle = isMultiAngle
        self.angleClipURLs = angleClipURLs
        self.clipStartTimes = clipStartTimes
    }
}

/// One stream declared by the playlist STN table of the first PlayItem.
public struct BDMVTrackInfo: Sendable, Hashable, Identifiable {
    /// The elementary stream type.
    public enum Kind: String, Sendable, Hashable {
        /// A video stream.
        case video
        /// An audio stream.
        case audio
        /// A PGS subtitle stream.
        case subtitle
    }

    /// The stream type.
    public let kind: Kind
    /// MPEG-TS PID in the main clip (`0x1011` video, `0x1100...` audio, `0x1200...` PGS).
    public let pid: Int
    /// STN `stream_coding_type` (`0x1B` H.264, `0x80` LPCM, `0x90` PGS, ...).
    public let codingType: Int
    /// FFmpeg codec name (`"h264"`, `"pcm_bluray"`, `"truehd"`, `"hdmv_pgs_subtitle"`).
    public let codec: String
    /// ISO 639-2 code from the STN table (`"eng"`), when declared.
    public let languageCode: String?
    /// Video format (`"1080p"`) or audio presentation (`"stereo"`, `"multichannel"`).
    public let format: String?
    /// Video frame rate code as text (`"23.976"`), nil for audio and subtitles.
    public let frameRate: String?
    /// Audio sample rate in Hz, nil for video and subtitles.
    public let sampleRate: Int?

    /// The stream ``pid``.
    public var id: Int { pid }

    /// Creates a track description.
    public init(
        kind: Kind, pid: Int, codingType: Int, codec: String, languageCode: String?,
        format: String? = nil, frameRate: String? = nil, sampleRate: Int? = nil
    ) {
        self.kind = kind
        self.pid = pid
        self.codingType = codingType
        self.codec = codec
        self.languageCode = languageCode
        self.format = format
        self.frameRate = frameRate
        self.sampleRate = sampleRate
    }
}

/// One `BDMV/PLAYLIST/<id>.mpls`: its PlayItems as one timeline, chapters, angles and tracks.
public struct BDMVPlaylistInfo: Sendable, Hashable, Identifiable {
    /// The number in the file name (`00800.mpls` is 800).
    public let playlistID: Int
    /// Location of the `.mpls` file.
    public let fileURL: URL
    /// Sum of the PlayItem durations (90 kHz).
    public let duration: RationalTime
    /// PlayItems in playback order.
    public let playItems: [BDMVPlayItemInfo]
    /// The most angles any PlayItem offers (`>= 1`).
    public let angleCount: Int
    /// Chapters from the PlayListMark table, in order.
    public let chapters: [BDMVChapterInfo]
    /// Video streams from the first PlayItem's STN table.
    public let videoTracks: [BDMVTrackInfo]
    /// Audio streams from the first PlayItem's STN table.
    public let audioTracks: [BDMVTrackInfo]
    /// PGS streams from the first PlayItem's STN table.
    public let subtitleTracks: [BDMVTrackInfo]

    /// The ``playlistID``.
    public var id: Int { playlistID }
    /// The playlist file name (`00800.mpls`).
    public var fileName: String { fileURL.lastPathComponent }

    /// Creates a playlist description.
    public init(
        playlistID: Int, fileURL: URL, duration: RationalTime, playItems: [BDMVPlayItemInfo], angleCount: Int,
        chapters: [BDMVChapterInfo], videoTracks: [BDMVTrackInfo], audioTracks: [BDMVTrackInfo], subtitleTracks: [BDMVTrackInfo]
    ) {
        self.playlistID = playlistID
        self.fileURL = fileURL
        self.duration = duration
        self.playItems = playItems
        self.angleCount = angleCount
        self.chapters = chapters
        self.videoTracks = videoTracks
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
    }
}

/// The playable playlists of a decrypted Blu-ray folder: missing-clip playlists, stubs under
/// five seconds and duplicates (same clips and times) are left out. A selection made by opening a
/// specific playlist also retains that playlist, even if it is a stub or duplicate.
public struct BDMVCatalog: Sendable, Hashable {
    /// The folder that contains `BDMV/`.
    public let rootURL: URL
    /// The `BDMV` folder itself (any letter case).
    public let bdmvURL: URL
    /// Kept playlists in ascending ID order.
    public let playlists: [BDMVPlaylistInfo]

    /// The longest playlist, the lowest ID among equals.
    public var mainPlaylist: BDMVPlaylistInfo? {
        playlists.max { lhs, rhs in
            lhs.duration.rawPTS != rhs.duration.rawPTS
                ? lhs.duration.rawPTS < rhs.duration.rawPTS
                : lhs.playlistID > rhs.playlistID
        }
    }

    /// The kept playlist with `playlistID`, or `nil` when it was filtered out or does not exist.
    public func playlist(_ playlistID: Int) -> BDMVPlaylistInfo? {
        playlists.first { $0.playlistID == playlistID }
    }

    /// Creates a catalog.
    public init(rootURL: URL, bdmvURL: URL, playlists: [BDMVPlaylistInfo]) {
        self.rootURL = rootURL
        self.bdmvURL = bdmvURL
        self.playlists = playlists
    }
}

/// Why an input track cannot reach the Matroska output.
public enum BDMVOmittedStreamReason: Sendable, Hashable {
    /// The playlist declares a PID that the transport stream does not expose.
    case missingFromTransport
    /// The PlayItem reader cannot route this stream across clips.
    case unmappedStream
    /// Only the primary video track is exported.
    case secondaryVideo
    /// The codec is unknown or unsupported by this remuxer.
    case unsupportedCodec
    /// The stream is neither video, audio nor subtitles.
    case unsupportedMediaType
}

/// An elementary stream identified by transport PID and codec, including shared PIDs.
public struct BDMVRemuxStream: Sendable, Hashable {
    /// MPEG transport packet identifier.
    public let pid: Int
    /// Demuxer index, absent for a missing playlist declaration.
    public let sourceIndex: Int?
    /// Source codec name.
    public let codec: String
    /// Matroska codec name after any LPCM rewrap, absent for omissions.
    public let outputCodec: String?
}

/// A stream excluded from the remux and the decision that excluded it.
public struct BDMVOmittedStream: Sendable, Hashable {
    /// Original stream identity.
    public let stream: BDMVRemuxStream
    /// Reason for exclusion.
    public let reason: BDMVOmittedStreamReason
}

/// Handling of TrueHD and its companion AC-3 substream on the same PID.
public enum BDMVSharedPIDAudioStatus: Sendable, Hashable {
    /// No TrueHD track was detected.
    case notDetected
    /// TrueHD was detected without a separately exposed AC-3 companion.
    case coreNotExposed
    /// Both codecs are routed to separate output tracks.
    case bothIncluded
    /// At least one detected pair could not be routed in full.
    case partiallyOmitted
}

/// Enhancement layer handling based on Blu-ray video PIDs and Dolby Vision configuration.
public enum BDMVDolbyVisionELStatus: Sendable, Hashable {
    /// No enhancement layer was signaled.
    case notDetected
    /// The main stream signals an in-band enhancement layer and is copied intact.
    case preservedInPrimary
    /// A separate enhancement stream is excluded by the single-video export policy.
    case separateLayerOmitted
}

/// Half-open interval on the original playlist clock.
public struct BDMVRemuxTimeRange: Sendable, Hashable {
    /// Inclusive presentation start.
    public let start: RationalTime
    /// Exclusive presentation end.
    public let end: RationalTime
}

/// Chapter on the output clock, including any retained lead-in in the first sliced chapter.
public struct BDMVRemuxChapter: Sendable, Hashable {
    /// Original one-based playlist chapter number.
    public let sourceIndex: Int
    /// Inclusive start relative to the retained keyframe.
    public let startTime: RationalTime
    /// Exclusive end relative to the retained keyframe.
    public let endTime: RationalTime
}

/// Read-only projection of a lossless Blu-ray playlist export.
public struct BDMVRemuxPlan: Sendable, Hashable {
    /// Numeric playlist identifier.
    public let playlistID: Int
    /// Selected one-based camera angle.
    public let angle: Int
    /// Inclusive one-based chapter selection, or nil for the entire playlist.
    public let chapterRange: ClosedRange<Int>?
    /// Requested chapter boundaries on the playlist clock.
    public let requestedTimeRange: BDMVRemuxTimeRange
    /// Expected primary presentation bounds including retained GOPs.
    public let plannedTimeRange: BDMVRemuxTimeRange
    /// Extra presentation time before the requested start.
    public let estimatedKeyframeLeadIn: RationalTime
    /// Streams in output order.
    public let includedStreams: [BDMVRemuxStream]
    /// Streams excluded by transport availability or remux policy.
    public let omittedStreams: [BDMVOmittedStream]
    /// Handling of shared TrueHD and AC-3 PIDs.
    public let sharedPIDAudioStatus: BDMVSharedPIDAudioStatus
    /// Enhancement layer detection and routing.
    public let dolbyVisionELStatus: BDMVDolbyVisionELStatus
    /// Chapter table on the output clock.
    public let chapters: [BDMVRemuxChapter]
    /// Payload bytes plus estimated Matroska block and header overhead.
    public let estimatedOutputBytes: UInt64
}

/// Packet totals for one Matroska track, measured at the muxer input.
public struct BDMVRemuxStreamStats: Sendable, Hashable {
    /// Source and output codec identity.
    public let stream: BDMVRemuxStream
    /// Packets after display-set assembly and LPCM repacking.
    public internal(set) var packetCount: UInt64 = 0
    /// Payload bytes excluding container overhead.
    public internal(set) var byteCount: UInt64 = 0
}

/// Timing adjustments made while writing the spliced playlist.
public struct BDMVTimestampCorrections: Sendable, Hashable {
    /// Playlist timestamp subtracted from each stream before rescaling.
    public let origin: RationalTime
    /// Original clip to playlist offsets in 90 kHz ticks by selected PlayItem index.
    public let playItemOffsets: [Int: Int64]
    /// Missing decode timestamps filled from presentation timestamps.
    public internal(set) var synthesizedDTS = 0
    /// Repeated or regressing decode timestamps advanced by one output tick.
    public internal(set) var advancedDTS = 0
    /// Presentation timestamps raised to the corrected decode time.
    public internal(set) var raisedPTS = 0
}

/// Measurements for a successfully closed lossless Matroska export.
public struct BDMVRemuxReport: Sendable, Hashable {
    /// Selection and routing used by this export.
    public let plan: BDMVRemuxPlan
    /// Requested half-open interval on the playlist.
    public var requestedTimeRange: BDMVRemuxTimeRange { plan.requestedTimeRange }
    /// Primary presentation interval measured during packet copy.
    public let actualTimeRange: BDMVRemuxTimeRange
    /// Duration retained before the requested start.
    public var appliedKeyframeLeadIn: RationalTime { plan.estimatedKeyframeLeadIn }
    /// Timeline normalization and monotonicity adjustments.
    public let timestampCorrections: BDMVTimestampCorrections
    /// Payload counts in output track order.
    public let streamStats: [BDMVRemuxStreamStats]
    /// Excluded tracks and reasons.
    public var omittedStreams: [BDMVOmittedStream] { plan.omittedStreams }
    /// Estimated container length in bytes.
    public var estimatedOutputBytes: UInt64 { plan.estimatedOutputBytes }
    /// File size after trailer write and close.
    public let actualOutputBytes: UInt64
    /// Chapter table supplied to the muxer.
    public var chapters: [BDMVRemuxChapter] { plan.chapters }
    /// Routing of shared TrueHD and AC-3 PIDs.
    public var sharedPIDAudioStatus: BDMVSharedPIDAudioStatus { plan.sharedPIDAudioStatus }
    /// Enhancement layer routing.
    public var dolbyVisionELStatus: BDMVDolbyVisionELStatus { plan.dolbyVisionELStatus }
    /// Source, processing path and library versions.
    public let provenance: ProcessingProvenance
}
