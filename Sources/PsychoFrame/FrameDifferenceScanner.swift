import CoreMedia
import Foundation
import ReelEngine

/// Off-clock comparison of two file, DVD title or BDMV playlist selections.
public struct FrameDifferenceScanRequest: Sendable {
    /// Reference presentation timeline.
    public let leader: MediaSource
    /// Source mapped onto the reference timeline.
    public let follower: MediaSource
    /// Inclusive leader presentation interval.
    public var timeRange: ClosedRange<RationalTime>?
    /// Mapping applied before matching follower pictures.
    public var comparisonOffset: ComparisonOffset
    /// Selection rule for equal-rate material.
    public var matchPolicy: FrameMatchPolicy
    /// Selection rule when the presentation durations differ.
    public var unequalFrameRatePolicy: UnequalFrameRatePolicy
    /// Reference temporal processing.
    public var leaderTransform: SourceTransform
    /// Comparison temporal processing.
    public var followerTransform: SourceTransform
    /// Reference color interpretation.
    public var leaderColorOverride: ColorOverride?
    /// Comparison color interpretation.
    public var followerColorOverride: ColorOverride?
    /// Optional common measurement window.
    public var regionOfInterest: RegionOfInterest?
    /// Sample space for all numeric thresholds.
    public var domain: MeasurementDomain
    /// Largest accepted absolute presentation error in seconds.
    public var timingDriftToleranceSeconds: Double
    /// Reject every nonzero sample error, regardless of numeric tolerances.
    public var requireBitExact: Bool
    /// Minimum acceptable sample-weighted PSNR.
    public var minPSNRDB: Double?
    /// Minimum acceptable global SSIM.
    public var minSSIM: Double?
    /// Maximum permitted error in code units.
    public var maxAbsoluteDeltaThreshold: Double?
    /// Maximum retained entries per report list. Totals and peak remain exact.
    public var maxReportEntries: Int

    /// Creates a lazy comparison. No source is opened until the first pull.
    public init(leader: MediaSource, follower: MediaSource, timeRange: ClosedRange<RationalTime>? = nil,
                comparisonOffset: ComparisonOffset = .none, matchPolicy: FrameMatchPolicy = .nearest,
                unequalFrameRatePolicy: UnequalFrameRatePolicy = .nearestPresentationTime,
                leaderTransform: SourceTransform = .none, followerTransform: SourceTransform = .none,
                leaderColorOverride: ColorOverride? = nil, followerColorOverride: ColorOverride? = nil,
                regionOfInterest: RegionOfInterest? = nil, domain: MeasurementDomain = .rawYCbCr,
                timingDriftToleranceSeconds: Double = 0.001, requireBitExact: Bool = true,
                minPSNRDB: Double? = nil, minSSIM: Double? = nil, maxAbsoluteDeltaThreshold: Double? = nil,
                maxReportEntries: Int = 10_000) {
        self.leader = leader
        self.follower = follower
        self.timeRange = timeRange
        self.comparisonOffset = comparisonOffset
        self.matchPolicy = matchPolicy
        self.unequalFrameRatePolicy = unequalFrameRatePolicy
        self.leaderTransform = leaderTransform
        self.followerTransform = followerTransform
        self.leaderColorOverride = leaderColorOverride
        self.followerColorOverride = followerColorOverride
        self.regionOfInterest = regionOfInterest
        self.domain = domain
        self.timingDriftToleranceSeconds = timingDriftToleranceSeconds
        self.requireBitExact = requireBitExact
        self.minPSNRDB = minPSNRDB
        self.minSSIM = minSSIM
        self.maxAbsoluteDeltaThreshold = maxAbsoluteDeltaThreshold
        self.maxReportEntries = maxReportEntries
    }
}

/// Pixel and sequence classification, independent of timestamp drift.
public enum FrameDifferenceKind: Sendable, Hashable {
    /// Samples meet the requested tolerances.
    case identical
    /// Samples violate at least one tolerance.
    case pixelDifference
    /// A follower picture has no leader counterpart.
    case insertedInFollower
    /// A leader picture has no follower counterpart.
    case missingInFollower
    /// Only the reference repeats its preceding picture.
    case duplicateInLeader
    /// Only the follower repeats its preceding picture.
    case duplicateInFollower
    /// The timeline explicitly excludes this position.
    case unmatchedGap
    /// The pictures cannot be measured in the requested domain.
    case incompatibleFormat
}

/// A single comparison with no retained pixel storage.
public struct FrameDifferenceSample: Sendable, Hashable {
    /// Sequence or pixel classification.
    public let kind: FrameDifferenceKind
    /// Reference identity, absent on insertions.
    public let leader: FrameIdentity?
    /// Comparison identity, absent on gaps and omissions.
    public let follower: FrameIdentity?
    /// Follower presentation time minus the mapped target in seconds.
    public let timingDeltaSeconds: Double?
    /// Whether the absolute timing error exceeds the requested tolerance.
    public let hasTimingDrift: Bool
    /// Pooled PSNR, absent when no comparison was possible.
    public let psnrDB: Double?
    /// Global similarity, absent when no comparison was possible.
    public let ssim: Double?
    /// Average absolute sample error in code units.
    public let meanAbsoluteDelta: Double?
    /// Largest absolute sample error in code units.
    public let maxAbsoluteDelta: Double?
    /// True only for zero error in the requested domain and region.
    public let isBitExact: Bool
    /// Whether measured pixels failed the configured thresholds, including asymmetric repeats.
    public let differs: Bool
}

/// One pull from the scanner.
public struct FrameDifferenceUpdate: Sendable {
    /// One-based progress including unpaired pictures.
    public let inspected: Int
    /// Classification and metrics for this position.
    public let sample: FrameDifferenceSample
    /// Measurement recipe, absent for unmeasurable positions.
    public let provenance: ProcessingProvenance?
}

/// Inclusive run of consecutive rejected pixel comparisons.
public struct FrameDifferenceSpan: Sendable, Hashable {
    /// First differing pair.
    public let first: FrameDifferenceSample
    /// Last differing pair.
    public fileprivate(set) var last: FrameDifferenceSample
    /// Number of consecutive differences.
    public fileprivate(set) var count: Int
}

/// An insertion, omission, gap, repeat or format mismatch.
public struct FrameSequenceAnomaly: Sendable, Hashable {
    /// Sequence classification.
    public let kind: FrameDifferenceKind
    /// Reference position when present.
    public let leader: FrameIdentity?
    /// Comparison position when present.
    public let follower: FrameIdentity?
}

/// Bounded summary of a comparison pass.
public struct FrameDifferenceReport: Sendable {
    /// Number of two-sided comparisons, including incompatible formats.
    public fileprivate(set) var totalPairsInspected = 0
    /// Number of comparisons failing pixel thresholds.
    public fileprivate(set) var differingFrameCount = 0
    /// Exact pixel matches outside the timing tolerance.
    public fileprivate(set) var timingOnlyDriftCount = 0
    /// First rejected pair with the largest absolute error.
    public fileprivate(set) var peakDifferenceSample: FrameDifferenceSample?
    /// Consecutive rejected comparisons in presentation order.
    public fileprivate(set) var spans: [FrameDifferenceSpan] = []
    /// Sequence events in presentation order.
    public fileprivate(set) var anomalies: [FrameSequenceAnomaly] = []
    /// True if either detail list reached its storage limit and omitted events.
    public fileprivate(set) var truncated = false
    /// First successful measurement recipe, absent for an empty or wholly unmatched scan.
    public fileprivate(set) var provenance: ProcessingProvenance?

    private var extending = false

    mutating func append(_ update: FrameDifferenceUpdate, limit: Int) {
        let sample = update.sample
        if provenance == nil { provenance = update.provenance }
        if sample.leader != nil && sample.follower != nil { totalPairsInspected += 1 }
        if sample.isBitExact && sample.hasTimingDrift { timingOnlyDriftCount += 1 }
        if sample.kind != .identical && sample.kind != .pixelDifference {
            if anomalies.count < limit {
                anomalies.append(.init(kind: sample.kind, leader: sample.leader, follower: sample.follower))
            } else { truncated = true }
        }
        guard sample.differs else { extending = false; return }
        differingFrameCount += 1
        if (sample.maxAbsoluteDelta ?? 0) > (peakDifferenceSample?.maxAbsoluteDelta ?? -1) {
            peakDifferenceSample = sample
        }
        if extending {
            spans[spans.count - 1].last = sample
            spans[spans.count - 1].count += 1
        } else if spans.count < limit {
            spans.append(.init(first: sample, last: sample, count: 1))
            extending = true
        } else { truncated = true }
    }
}

private extension FrameIdentity {
    var scanTime: RationalTime { transformedInterval?.lowerBound ?? normalizedTimelinePTS }
    var scanIndex: Int { transformedOrdinal ?? presentationIndex ?? 0 }
    var scanDuration: CMTime? {
        if let interval = transformedInterval { return interval.upperBound.cmTime - interval.lowerBound.cmTime }
        return originalDuration?.cmTime
    }
}

/// Keeps only adjacent picture fingerprints. Reports consume the same updates as stream clients.
struct FramePairAccumulator {
    let request: FrameDifferenceScanRequest
    private var previousLeader: Data?
    private var previousFollower: Data?
    private var inspected = 0

    init(_ request: FrameDifferenceScanRequest) { self.request = request }

    mutating func inspect(_ a: SoftwareVideoFrame?, _ b: SoftwareVideoFrame?,
                          target: RationalTime? = nil, gap: Bool = false) throws -> FrameDifferenceUpdate {
        try Task.checkCancellation()
        let left = a?.allPlaneSHA256()
        let right = b?.allPlaneSHA256()
        var kind: FrameDifferenceKind = gap ? .unmatchedGap : a == nil ? .insertedInFollower : .missingInFollower
        var metrics: FrameMetricResult?
        var delta: Double?
        var differs = false
        if let a, let b {
            delta = (b.identity.scanTime.cmTime - (target ?? a.identity.scanTime).cmTime).seconds
            do {
                let result = try PsychoFrameTools.compareFrames(a, b, domain: request.domain, regionOfInterest: request.regionOfInterest)
                metrics = result
                differs = result.maxAbsoluteDelta > 0 && (request.requireBitExact
                    || result.psnr < (request.minPSNRDB ?? -.infinity)
                    || result.ssim < (request.minSSIM ?? -.infinity)
                    || result.maxAbsoluteDelta > (request.maxAbsoluteDeltaThreshold ?? .infinity))
                kind = differs ? .pixelDifference : .identical
                if differs && (left == previousLeader) != (right == previousFollower) {
                    kind = left == previousLeader ? .duplicateInLeader : .duplicateInFollower
                }
            } catch let error as FrameMetricError {
                if error == .invalidRegionOfInterest { throw error }
                kind = .incompatibleFormat
            }
        }
        previousLeader = left
        previousFollower = right
        inspected += 1
        let sample = FrameDifferenceSample(
            kind: kind, leader: a?.identity, follower: b?.identity, timingDeltaSeconds: delta,
            hasTimingDrift: abs(delta ?? 0) > request.timingDriftToleranceSeconds,
            psnrDB: metrics?.psnr, ssim: metrics?.ssim, meanAbsoluteDelta: metrics?.meanAbsoluteDelta,
            maxAbsoluteDelta: metrics?.maxAbsoluteDelta, isBitExact: metrics?.maxAbsoluteDelta == 0, differs: differs)
        return .init(inspected: inspected, sample: sample, provenance: metrics?.provenance)
    }
}

private extension ExtractionCursor {
    func scanFrame() async throws -> SoftwareVideoFrame? {
        guard let picture = try await nextPicture() else { return nil }
        return try autoreleasepool {
            try picture.result(.init(target: .frameIndex(picture.ordinal)), configuration: session.configuration,
                               scaler: PictureScaler()).frame
        }
    }
}

// Only one leader and the bracketing follower pictures are live. Skipped followers
// are emitted one at a time, without buffering a long discontinuity.
private actor DifferenceCursor {
    let request: FrameDifferenceScanRequest
    let leader: ExtractionCursor
    let follower: ExtractionCursor
    private var pairs: FramePairAccumulator
    private var pending: SoftwareVideoFrame?
    private var current: SoftwareVideoFrame?
    private var next: SoftwareVideoFrame?
    private var used = false
    private var exhausted = false
    private var started = false
    private var pulling = false
    private var finished = false

    init(_ request: FrameDifferenceScanRequest) {
        self.request = request
        pairs = FramePairAccumulator(request)
        leader = ExtractionCursor(FrameExtractor(configuration: .init(
            source: request.leader, transform: request.leaderTransform, defaultColorOverride: request.leaderColorOverride ?? .init())))
        follower = ExtractionCursor(FrameExtractor(configuration: .init(
            source: request.follower, transform: request.followerTransform, defaultColorOverride: request.followerColorOverride ?? .init())))
    }

    nonisolated func abort() {
        leader.interrupt.abort()
        follower.interrupt.abort()
    }

    private func loadFollower() async throws {
        if current == nil && !exhausted {
            current = try await follower.scanFrame()
            exhausted = current == nil
        }
        if next == nil && !exhausted {
            next = try await follower.scanFrame()
            exhausted = next == nil
        }
    }

    private func advance() {
        current = next
        next = nil
        used = false
    }

    private func inspect(_ a: SoftwareVideoFrame?, _ b: SoftwareVideoFrame?,
                         target: RationalTime? = nil, gap: Bool = false) throws -> FrameDifferenceUpdate {
        try autoreleasepool { try pairs.inspect(a, b, target: target, gap: gap) }
    }

    func pull() async throws -> FrameDifferenceUpdate? {
        guard !pulling, request.timingDriftToleranceSeconds.isFinite, request.timingDriftToleranceSeconds >= 0,
              request.maxReportEntries >= 0 else { throw TimelineError.invalidArgument }
        pulling = true
        defer { pulling = false }
        while !finished {
            try Task.checkCancellation()
            if pending == nil { pending = try await leader.scanFrame() }
            guard let frame = pending else {
                guard request.timeRange == nil, request.comparisonOffset == .none else { break }
                if used { advance() }
                try await loadFollower()
                guard let current else { break }
                advance()
                return try inspect(nil, current)
            }
            let time = frame.identity.scanTime
            if let range = request.timeRange {
                if time.cmTime < range.lowerBound.cmTime { pending = nil; continue }
                if time.cmTime > range.upperBound.cmTime { break }
            }
            guard let position = request.comparisonOffset.mapLeaderToFollower(pts: time, frameIndex: frame.identity.scanIndex) else {
                pending = nil
                started = false
                return try inspect(frame, nil, gap: true)
            }
            try await loadFollower()
            guard let candidate = current else {
                pending = nil
                return try inspect(frame, nil)
            }
            let duration = candidate.identity.scanDuration
            let unequal = duration != frame.identity.scanDuration
            let policy = unequal ? request.unequalFrameRatePolicy.matchPolicy : request.matchPolicy
            let offset = position.frameOffset
            let shift = (duration?.seconds ?? 0) * Double(offset)
            let target = offset == 0 ? position.pts.cmTime :
                position.pts.cmTime + CMTime(seconds: shift, preferredTimescale: 1_000_000_000)
            let here = candidate.identity.scanTime.cmTime
            let after = next?.identity.scanTime.cmTime
            let move: Bool
            let matches: Bool
            if let ordinal = position.frameIndex {
                move = candidate.identity.scanIndex < ordinal
                matches = candidate.identity.scanIndex == ordinal
            } else {
                switch policy {
                case .nearest:
                    move = after.map { target - here > $0 - target } ?? false
                    matches = target >= here || !used
                case .previous:
                    move = after.map { $0 <= target } ?? false
                    matches = here <= target
                case .next, .exact:
                    move = here < target
                    matches = policy == .next || here == target
                }
            }
            if move {
                let insertion = !used && (started || (request.timeRange == nil && request.comparisonOffset == .none))
                advance()
                if insertion { return try inspect(nil, candidate) }
                continue
            }
            pending = nil
            started = true
            let pastEnd = next == nil && target > here && target >= here + (duration ?? .zero)
            guard matches, !pastEnd, !used || unequal else { return try inspect(frame, nil) }
            used = true
            return try inspect(frame, candidate, target: RationalTime(comparisonTime: target))
        }
        finished = true
        return nil
    }
}

extension PsychoFrameTools {
    /// Returns the first pixel rejection or sequence anomaly. Timing-only drift is skipped.
    public static func findFirstDifference(_ request: FrameDifferenceScanRequest) async throws -> FrameDifferenceSample? {
        try Task.checkCancellation()
        for try await update in streamFrameDifferences(request) where update.sample.kind != .identical {
            try Task.checkCancellation()
            return update.sample
        }
        try Task.checkCancellation()
        return nil
    }

    /// Finds the next rejection or anomaly strictly after a leader ordinal or presentation time.
    public static func findNextDifference(_ request: FrameDifferenceScanRequest,
                                          after startTarget: FrameExtractionTarget) async throws -> FrameDifferenceSample? {
        try Task.checkCancellation()
        for try await update in streamFrameDifferences(request) where update.sample.kind != .identical {
            try Task.checkCancellation()
            guard let id = update.sample.leader ?? update.sample.follower else { continue }
            switch startTarget {
            case .frameIndex(let index) where id.scanIndex > index: return update.sample
            case .pts(let pts) where id.scanTime.cmTime > pts.cmTime: return update.sample
            default: continue
            }
        }
        try Task.checkCancellation()
        return nil
    }

    /// Pulls one comparison per demand with cooperative cancellation of both media readers.
    public static func streamFrameDifferences(_ request: FrameDifferenceScanRequest) -> AsyncThrowingStream<FrameDifferenceUpdate, Error> {
        let cursor = DifferenceCursor(request)
        return AsyncThrowingStream(unfolding: {
            try Task.checkCancellation()
            let job = Task(priority: .background) { try await cursor.pull() }
            return try await withTaskCancellationHandler {
                do {
                    let update = try await job.value
                    try Task.checkCancellation()
                    return update
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
            } onCancel: {
                job.cancel()
                cursor.abort()
            }
        })
    }

    /// Reduces the pull stream into bounded detail lists and exact totals.
    public static func scanFrameDifferences(_ request: FrameDifferenceScanRequest) async throws -> FrameDifferenceReport {
        var report = FrameDifferenceReport()
        for try await update in streamFrameDifferences(request) {
            report.append(update, limit: request.maxReportEntries)
        }
        try Task.checkCancellation()
        return report
    }
}
