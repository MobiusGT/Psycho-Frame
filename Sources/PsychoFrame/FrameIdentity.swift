import Foundation

extension RationalTime: Codable, Comparable {
    private enum CodingKeys: CodingKey { case rawPTS, normalizedPTS, timebase }

    /// Encodes both tick counts and the original time base without rescaling.
    public func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(rawPTS, forKey: .rawPTS)
        try data.encode(normalizedPTS, forKey: .normalizedPTS)
        try data.encode(timebase, forKey: .timebase)
    }

    /// Restores an exact timestamp with a representable stream origin.
    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try data.decode(Int64.self, forKey: .rawPTS)
        let normalized = try data.decode(Int64.self, forKey: .normalizedPTS)
        guard let origin = Int64(exactly: Int128(raw) - Int128(normalized)) else {
            throw DecodingError.dataCorruptedError(forKey: .normalizedPTS, in: data, debugDescription: "Invalid origin")
        }
        self.init(rawPTS: raw, startPTS: origin, timebase: try data.decode(Rational.self, forKey: .timebase))
    }

    /// Orders normalized times exactly, breaking ties by representation to match structural equality.
    /// Invalid time bases sort before valid ones.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.timebase
        let b = rhs.timebase
        let validA = a.num > 0 && a.den > 0
        let validB = b.num > 0 && b.den > 0
        if validA != validB { return validB }
        if validA {
            let left = Int128(lhs.normalizedPTS) * Int128(a.num) * Int128(b.den)
            let right = Int128(rhs.normalizedPTS) * Int128(b.num) * Int128(a.den)
            if left != right { return left < right }
        }
        return (a.num, a.den, lhs.normalizedPTS, lhs.rawPTS) < (b.num, b.den, rhs.normalizedPTS, rhs.rawPTS)
    }
}

/// Decoder that produced the sample.
public enum ActiveDecodePath: String, Sendable, Hashable, Codable {
    /// Hardware video decoding.
    case hardware
    /// Software decode preserving source samples.
    case softwareRaw
    /// Independent software decode outside the playback clock.
    case offClockSoftware
}

/// Origin of a presentation timestamp.
public enum TimestampProvenance: String, Sendable, Hashable, Codable {
    /// Explicit presentation timestamp.
    case pts
    /// Decode timestamp substituted for missing PTS.
    case dtsFallback
    /// Neither packet timestamp was present.
    case zeroFallback
    /// Derived from neighboring samples.
    case interpolated
    /// Generated on a new timeline.
    case synthesized
}

/// Reliability of a timeline position.
public enum TimingConfidence: String, Sendable, Hashable, Codable {
    /// Directly established.
    case exact
    /// Estimated from timing data.
    case estimated
    /// Selected by a fallback rule.
    case fallback
    /// Insufficient evidence to establish timing.
    case uncertain
}

/// Picture coding type when established.
public enum VideoPictureType: String, Sendable, Hashable, Codable {
    /// Intra picture or demuxer keyframe.
    case i
    /// Predictive picture.
    case p
    /// Bidirectionally predicted picture.
    case b
    /// No reliable picture classification.
    case unknown
}

/// Part of a source picture contributing to an output.
public enum SourceField: String, Sendable, Hashable, Codable {
    /// Both fields or a progressive frame.
    case frame
    /// Top field only.
    case top
    /// Bottom field only.
    case bottom
}

/// A source picture or field used to construct an output frame.
public struct ContributingFrameReference: Sendable, Hashable, Codable {
    /// Zero-based source presentation ordinal.
    public let sourceOrdinal: Int
    /// Selected field or whole frame.
    public let field: SourceField
    /// PlayItem occurrence for repeated clips.
    public let bdmvSegmentOccurrence: Int?

    /// Creates a ContributingFrameReference value.
    public init(
        sourceOrdinal: Int,
        field: SourceField = .frame,
        bdmvSegmentOccurrence: Int? = nil
    ) {
        self.sourceOrdinal = sourceOrdinal
        self.field = field
        self.bdmvSegmentOccurrence = bdmvSegmentOccurrence
    }
}

/// Trace of a picture from its source and decoder to its transformed timeline.
public struct FrameIdentity: Sendable, Hashable, Codable {
    /// Stable identity assigned to the source.
    public let sourceID: UUID
    /// Revision of the source contents.
    public let sourceRevision: UInt64
    /// Demuxer stream index.
    public let streamIndex: Int
    /// PlayItem occurrence in a branched playlist.
    public let bdmvSegmentOccurrence: Int?
    /// Container presentation time before fallback.
    public let originalPTS: RationalTime?
    /// Container decode time.
    public let originalDTS: RationalTime?
    /// Original sample duration.
    public let originalDuration: RationalTime?
    /// Position on the source timeline.
    public let normalizedTimelinePTS: RationalTime
    /// Output interval after temporal processing.
    public let transformedInterval: ClosedRange<RationalTime>?
    /// Zero-based source presentation index.
    public let presentationIndex: Int?
    /// Zero-based transformed output index.
    public let transformedOrdinal: Int?
    /// Producing decoder instance.
    public let decoderInstanceID: UUID?
    /// Clock generation across seeks.
    public let syncGenerationID: UInt64?
    /// Extraction request identifier.
    public let requestID: UUID?
    /// Decoder used for this picture.
    public let decodePath: ActiveDecodePath
    /// Revision of the applied transform.
    public let transformRevision: UInt64
    /// Source fields in contribution order.
    public let contributingSourceFrames: [ContributingFrameReference]
    /// How the presentation time was selected.
    public let timestampProvenance: TimestampProvenance
    /// Reliability of the chosen time.
    public let timingConfidence: TimingConfidence

    /// Creates a FrameIdentity value.
    public init(
        sourceID: UUID,
        sourceRevision: UInt64 = 0,
        streamIndex: Int,
        bdmvSegmentOccurrence: Int? = nil,
        originalPTS: RationalTime? = nil,
        originalDTS: RationalTime? = nil,
        originalDuration: RationalTime? = nil,
        normalizedTimelinePTS: RationalTime,
        transformedInterval: ClosedRange<RationalTime>? = nil,
        presentationIndex: Int? = nil,
        transformedOrdinal: Int? = nil,
        decoderInstanceID: UUID? = nil,
        syncGenerationID: UInt64? = nil,
        requestID: UUID? = nil,
        decodePath: ActiveDecodePath,
        transformRevision: UInt64 = 0,
        contributingSourceFrames: [ContributingFrameReference] = [],
        timestampProvenance: TimestampProvenance,
        timingConfidence: TimingConfidence
    ) {
        self.sourceID = sourceID
        self.sourceRevision = sourceRevision
        self.streamIndex = streamIndex
        self.bdmvSegmentOccurrence = bdmvSegmentOccurrence
        self.originalPTS = originalPTS
        self.originalDTS = originalDTS
        self.originalDuration = originalDuration
        self.normalizedTimelinePTS = normalizedTimelinePTS
        self.transformedInterval = transformedInterval
        self.presentationIndex = presentationIndex
        self.transformedOrdinal = transformedOrdinal
        self.decoderInstanceID = decoderInstanceID
        self.syncGenerationID = syncGenerationID
        self.requestID = requestID
        self.decodePath = decodePath
        self.transformRevision = transformRevision
        self.contributingSourceFrames = contributingSourceFrames
        self.timestampProvenance = timestampProvenance
        self.timingConfidence = timingConfidence
    }
}
