import CoreMedia
import Foundation

/// How two half-open spans correspond.
public enum AlignmentSegmentKind: String, Sendable, Hashable, Codable {
    /// One second on either timeline represents the same elapsed time.
    case matched
    /// Elapsed leader time is scaled by the segment's speed ratio.
    case speedAdjusted
    /// No corresponding follower picture exists.
    case unmatchedGap
}

/// A half-open interval on the normalized leader timeline.
public struct AlignmentSegment: Sendable, Hashable, Codable {
    /// Inclusive leader anchor.
    public let leaderStartPTS: RationalTime
    /// Exclusive upper bound.
    public let leaderEndPTS: RationalTime
    /// Follower time at the anchor, defaulting to the leader anchor.
    public let followerStartPTS: RationalTime?
    /// Additional offset in presentation frames, when supplied.
    public let frameOffset: Int?
    /// Time correction added after scaling about the anchor.
    public let ptsOffset: RationalTime
    /// Follower seconds per leader second for a speed-adjusted span.
    public let speedRatio: Double
    /// Correspondence rule for this interval.
    public let kind: AlignmentSegmentKind
    /// Host or estimator confidence, conventionally from zero to one.
    public let confidence: Double

    /// Creates a segment. Supply a positive finite ratio for speed adjustments.
    public init(leaderStartPTS: RationalTime, leaderEndPTS: RationalTime, followerStartPTS: RationalTime? = nil,
                frameOffset: Int? = nil, ptsOffset: RationalTime = .init(milliseconds: 0),
                speedRatio: Double = 1, kind: AlignmentSegmentKind = .matched, confidence: Double = 1) {
        self.leaderStartPTS = leaderStartPTS
        self.leaderEndPTS = leaderEndPTS
        self.followerStartPTS = followerStartPTS
        self.frameOffset = frameOffset
        self.ptsOffset = ptsOffset
        self.speedRatio = speedRatio
        self.kind = kind
        self.confidence = confidence
    }
}

/// A mapped follower coordinate. A frame offset takes precedence for indexed, unit-speed mappings.
public struct FollowerPosition: Sendable, Hashable, Codable {
    /// Normalized follower time before any frame correction.
    public let pts: RationalTime
    /// Corresponding ordinal when explicitly mapped by frame.
    public let frameIndex: Int?
    /// Local follower rate multiplier.
    public let speedRatio: Double
    /// Correction applied to the resolved time when no ordinal is available.
    public let frameOffset: Int
}

extension RationalTime {
    init?(comparisonTime time: CMTime) {
        guard time.isNumeric, time.timescale > 0 else { return nil }
        self.init(rawPTS: time.value, timebase: Rational(1, time.timescale))
    }
}

/// Manual or measured correspondence between two normalized presentation timelines.
public struct TimelineAlignment: Sendable, Hashable, Codable {
    /// Frame correction outside explicit spans.
    public let globalFrameOffset: Int
    /// Time correction outside explicit spans.
    public let ptsOffset: RationalTime
    /// Overall confidence from the producer.
    public let confidence: Double
    /// Measured drift for reporting. Local speed adjustments are explicit.
    public let detectedDriftRatio: Double
    /// Whether the producer found edits inside the program.
    public let hasMidFileCuts: Bool
    /// Ordered rules. The first containing segment wins.
    public let segments: [AlignmentSegment]

    // Optional storage keeps pre-solver archives decodable and manual mappings compact.
    private var probeEvidence: [AlignmentProbeDiagnostic]?
    private var alternatives: [AlignmentCandidate]?

    /// Creates a mapping with identity defaults outside the listed spans.
    public init(globalFrameOffset: Int = 0, ptsOffset: RationalTime = .init(milliseconds: 0),
                confidence: Double = 1, detectedDriftRatio: Double = 1, hasMidFileCuts: Bool = false,
                segments: [AlignmentSegment] = []) {
        self.globalFrameOffset = globalFrameOffset
        self.ptsOffset = ptsOffset
        self.confidence = confidence
        self.detectedDriftRatio = detectedDriftRatio
        self.hasMidFileCuts = hasMidFileCuts
        self.segments = segments
    }

    /// Resolves a leader coordinate, returning nil for explicit gaps or invalid arithmetic.
    public func mapLeaderToFollower(pts: RationalTime, frameIndex: Int? = nil) -> FollowerPosition? {
        let time = pts.cmTime
        let segment = segments.first { $0.leaderStartPTS.cmTime <= time && time < $0.leaderEndPTS.cmTime }
        guard segment?.kind != .unmatchedGap else { return nil }
        let speed = segment?.kind == .speedAdjusted ? segment?.speedRatio ?? 1 : 1
        guard speed.isFinite, speed > 0 else { return nil }
        let anchor = segment?.leaderStartPTS.cmTime ?? .zero
        let destination = segment?.followerStartPTS?.cmTime ?? anchor
        let elapsed = time - anchor
        let scaled = speed == 1 ? elapsed : CMTime(seconds: elapsed.seconds * speed, preferredTimescale: 1_000_000_000)
        let delta = (segment?.ptsOffset ?? ptsOffset).cmTime
        guard let mapped = RationalTime(comparisonTime: destination + scaled + delta) else { return nil }
        let frames = segment.map { $0.frameOffset ?? 0 } ?? globalFrameOffset
        let ordinal = speed == 1 && destination == anchor && delta == .zero && frames != 0
            ? frameIndex.map { Int(clamping: Int128($0) + Int128(frames)) } : nil
        return FollowerPosition(pts: mapped, frameIndex: ordinal, speedRatio: speed, frameOffset: frames)
    }
}

/// Follower displacement, with positive values selecting later pictures.
public enum ComparisonOffset: Sendable, Hashable, Codable {
    /// Use the same normalized time.
    case none
    /// Select a follower ordinal relative to the leader frame.
    case frames(Int)
    /// Add an exact duration to the leader time.
    case ptsDelta(RationalTime)
    /// Apply a timeline correspondence.
    case piecewise(TimelineAlignment)

    /// Maps a leader coordinate, returning nil in a gap.
    public func mapLeaderToFollower(pts: RationalTime, frameIndex: Int? = nil) -> FollowerPosition? {
        switch self {
        case .none: return .init(pts: pts, frameIndex: nil, speedRatio: 1, frameOffset: 0)
        case .frames(let count):
            return .init(pts: pts, frameIndex: frameIndex.map { Int(clamping: Int128($0) + Int128(count)) },
                         speedRatio: 1, frameOffset: count)
        case .ptsDelta(let delta):
            guard let time = RationalTime(comparisonTime: pts.cmTime + delta.cmTime) else { return nil }
            return .init(pts: time, frameIndex: nil, speedRatio: 1, frameOffset: 0)
        case .piecewise(let alignment): return alignment.mapLeaderToFollower(pts: pts, frameIndex: frameIndex)
        }
    }
}

/// Selection rule at a normalized presentation time.
public enum FrameMatchPolicy: String, Sendable, Hashable, Codable {
    /// Require an equal timestamp.
    case exact
    /// Minimize absolute time difference, preferring earlier ties.
    case nearest
    /// Select the last frame at or before the target.
    case previous
    /// Select the first frame at or after the target.
    case next
}

/// Follower selection when presentation grids differ.
public enum UnequalFrameRatePolicy: String, Sendable, Hashable, Codable {
    /// Choose the closest presentation time.
    case nearestPresentationTime
    /// Round toward earlier pictures.
    case previousFrame
    /// Round toward later pictures.
    case nextFrame
    /// Reject noncoincident timestamps.
    case strictMatchOnly

    /// Equivalent timestamp selection policy.
    public var matchPolicy: FrameMatchPolicy {
        switch self {
        case .nearestPresentationTime: .nearest
        case .previousFrame: .previous
        case .nextFrame: .next
        case .strictMatchOnly: .exact
        }
    }
}

extension VideoPacketIndex {
    /// Binary search on normalized times without rounding to the follower tick grid.
    public func match(pts: RationalTime, policy: FrameMatchPolicy) -> VideoPacketEntry? {
        let target = pts.cmTime
        guard target.isNumeric, let first = entries.first, let last = entries.last,
              target >= rationalTime(for: first).cmTime else { return nil }
        let end = rationalTime(for: last).cmTime
        if target > end {
            let duration = RationalTime(rawPTS: last.duration, timebase: timebase).cmTime
            return target < end + duration && (policy == .nearest || policy == .previous) ? last : nil
        }
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if rationalTime(for: entries[mid]).cmTime < target { low = mid + 1 } else { high = mid }
        }
        guard let next = entry(atFrameIndex: low) else { return nil }
        let after = rationalTime(for: next).cmTime
        if after == target || policy == .next { return next }
        guard policy != .exact, let previous = entry(atFrameIndex: low - 1) else { return nil }
        return policy == .previous || target - rationalTime(for: previous).cmTime <= after - target ? previous : next
    }

    func resolve(_ position: FollowerPosition, policy: FrameMatchPolicy) -> VideoPacketEntry? {
        if let ordinal = position.frameIndex { return entry(atFrameIndex: ordinal) }
        guard let base = match(pts: position.pts, policy: policy) else { return nil }
        return entry(atFrameIndex: Int(clamping: Int128(base.frameIndex) + Int128(position.frameOffset)))
    }
}

/// Identifies a single atomic transport request across both decoders.
public struct ComparisonSyncToken: Sendable, Hashable, Codable {
    /// Unique request correlation identifier.
    public let requestID: UUID
    /// Monotonically increasing generation shared by all refinements.
    public let syncGenerationID: UInt64

    /// Creates a correlation token for both slots.
    public init(requestID: UUID = UUID(), syncGenerationID: UInt64) {
        self.requestID = requestID
        self.syncGenerationID = syncGenerationID
    }
}

extension TimelineAlignment {
    /// Evidence in leader presentation order, including unresolved probes and manual locks.
    public var diagnostics: [AlignmentProbeDiagnostic] { probeEvidence ?? [] }

    /// Competing hypotheses in descending confidence order.
    public var alternativeCandidates: [AlignmentCandidate] { alternatives ?? [] }

    func reporting(_ diagnostics: [AlignmentProbeDiagnostic], alternatives: [AlignmentCandidate]) -> Self {
        var result = self
        result.probeEvidence = diagnostics
        result.alternatives = alternatives
        return result
    }
}

/// Unambiguous alias for ``AlignmentOptions`` when a host file imports both `Foundation` and `PsychoFrame`.
///
/// `Foundation` declares its own `AlignmentOptions` option set on macOS, and the ``PsychoFrame``
/// namespace enum shadows module qualification. Use `TimelineAlignmentOptions` whenever both
/// `Foundation` and `PsychoFrame` are imported in the same file.
public typealias TimelineAlignmentOptions = AlignmentOptions

/// Controls an independent comparison solve. Pass a configuration enabling automatic alignment.
///
/// When importing both `Foundation` and `PsychoFrame` in the same file, refer to this type via
/// ``TimelineAlignmentOptions`` to avoid ambiguity with `Foundation.AlignmentOptions`.
public struct AlignmentOptions: Sendable, Hashable, Codable {
    /// Host opt-in captured at initialization.
    public let autoAlignmentEnabled: Bool
    /// Number of evenly spaced leader observations.
    public var probeCount: Int
    /// Length of each leader audio template in seconds.
    public var probeDurationSeconds: Double
    /// Maximum displacement on either side of each rate-adjusted prediction.
    public var maxSearchWindowSeconds: Double
    /// Mono correlation sample rate in hertz.
    public var audioSampleRate: Int
    /// Follower seconds per leader second to test before accepting a lock.
    public var candidateSpeedRatios: [Double]
    /// Minimum peak height in standard deviations above the sidelobe mean.
    public var minimumAudioConfidence: Double
    /// Maximum follower frame correction around an audio prediction.
    public var visualSnapRadiusFrames: Int
    /// Side length in samples of each square thumbnail.
    public var visualThumbnailSize: Int
    /// Search the full window visually when audio evidence is insufficient.
    public var allowVisualOnlyFallback: Bool
    /// Absolute leader audio stream index, or nil for the default.
    public var leaderAudioTrackIndex: Int?
    /// Absolute follower audio stream index, or nil for the default.
    public var followerAudioTrackIndex: Int?
    /// Upper bound on retained competing hypotheses.
    public var maxAlternativeCandidates: Int

    /// Creates a bounded search. The default configuration leaves automatic alignment disabled.
    public init(configuration: PsychoFrameConfiguration = .default, probeCount: Int = 5,
                probeDurationSeconds: Double = 4, maxSearchWindowSeconds: Double = 60,
                audioSampleRate: Int = 12_000,
                candidateSpeedRatios: [Double] = [1, 25 / (24000.0 / 1001), (24000.0 / 1001) / 25, 25.0 / 24, 24.0 / 25],
                minimumAudioConfidence: Double = 8, visualSnapRadiusFrames: Int = 12,
                visualThumbnailSize: Int = 32, allowVisualOnlyFallback: Bool = true,
                leaderAudioTrackIndex: Int? = nil, followerAudioTrackIndex: Int? = nil,
                maxAlternativeCandidates: Int = 3) {
        autoAlignmentEnabled = configuration.isEnabled(.autoAlignment)
        self.probeCount = probeCount
        self.probeDurationSeconds = probeDurationSeconds
        self.maxSearchWindowSeconds = maxSearchWindowSeconds
        self.audioSampleRate = audioSampleRate
        self.candidateSpeedRatios = candidateSpeedRatios
        self.minimumAudioConfidence = minimumAudioConfidence
        self.visualSnapRadiusFrames = visualSnapRadiusFrames
        self.visualThumbnailSize = visualThumbnailSize
        self.allowVisualOnlyFallback = allowVisualOnlyFallback
        self.leaderAudioTrackIndex = leaderAudioTrackIndex
        self.followerAudioTrackIndex = followerAudioTrackIndex
        self.maxAlternativeCandidates = maxAlternativeCandidates
    }
}

/// Evidence contributing to a single leader observation.
public struct AlignmentProbeDiagnostic: Sendable, Hashable, Codable {
    /// How a correspondence was selected.
    public enum Method: String, Sendable, Hashable, Codable {
        /// A moving sequence refined the audio estimate.
        case audioAndVisual
        /// Only audio established a reliable match.
        case audioOnly
        /// A moving sequence established a match independently.
        case visualFallback
        /// A caller supplied this correspondence.
        case manualAnchor
        /// Neither signal established a reliable match.
        case unresolved
    }

    /// Zero-based observation number.
    public let probeIndex: Int
    /// Normalized leader position.
    public let leaderProbeTime: RationalTime
    /// Local follower minus leader seconds before visual correction.
    public let audioOffsetSeconds: Double?
    /// Audio peak-to-sidelobe ratio in standard deviations.
    public let audioConfidence: Double?
    /// Follower seconds per leader second.
    public let speedRatio: Double
    /// Signed picture correction from the audio estimate, when present.
    public let visualSnapFrameDelta: Int?
    /// Sequence similarity from zero to one.
    public let visualMatchScore: Double?
    /// Selected evidence path.
    public let method: Method
}

/// A competing affine correspondence supported by one or more observations.
public struct AlignmentCandidate: Sendable, Hashable, Codable {
    /// Follower seconds at leader time zero.
    public let offsetSeconds: Double
    /// Follower seconds per leader second.
    public let speedRatio: Double
    /// Estimated reliability from zero to one.
    public let confidence: Double
    /// Observations supporting this hypothesis.
    public let diagnostics: [AlignmentProbeDiagnostic]
}

/// A caller-supplied correspondence. Indexed coordinates take precedence over timestamps.
public struct AlignmentAnchor: Sendable, Hashable, Codable {
    /// Normalized leader time.
    public let leaderPTS: RationalTime
    /// Optional leader presentation ordinal.
    public let leaderFrameIndex: Int?
    /// Normalized follower time.
    public let followerPTS: RationalTime
    /// Optional follower presentation ordinal.
    public let followerFrameIndex: Int?
    /// Confidence assigned to the lock, defaulting to one.
    public let lockWeight: Double?

    /// Pairs two normalized coordinates and optionally specifies their exact pictures.
    public init(leaderPTS: RationalTime, leaderFrameIndex: Int? = nil,
                followerPTS: RationalTime, followerFrameIndex: Int? = nil, lockWeight: Double? = nil) {
        self.leaderPTS = leaderPTS
        self.leaderFrameIndex = leaderFrameIndex
        self.followerPTS = followerPTS
        self.followerFrameIndex = followerFrameIndex
        self.lockWeight = lockWeight
    }
}

/// A synchronous progress snapshot delivered on the solve's executor.
public struct AlignmentProgress: Sendable, Hashable, Codable {
    /// Current processing phase.
    public enum Stage: String, Sendable, Hashable, Codable {
        /// Preparing presentation indexes.
        case indexing
        /// Searching for an audio peak.
        case audio
        /// Evaluating picture sequences.
        case visual
        /// All mapping rules have been assembled.
        case completed
    }
    /// Active processing phase.
    public let stage: Stage
    /// Number of fully evaluated probes.
    public let completedProbeCount: Int
    /// Requested number of automatic observations.
    public let totalProbeCount: Int
    /// Fraction of work completed, in zero through one.
    public let fractionCompleted: Double
}
