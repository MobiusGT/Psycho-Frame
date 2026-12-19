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
