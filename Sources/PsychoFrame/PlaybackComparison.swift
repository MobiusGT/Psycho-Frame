import Foundation
import Synchronization
import CoreMedia
import ReelCore
import ReelEngine

@MainActor
final class FollowerLink {
    weak var controller: PsychoFrameController?
    var offset: ComparisonOffset
    var policy: UnequalFrameRatePolicy
    let mixed: Bool

    init(_ controller: PsychoFrameController, offset: ComparisonOffset, policy: UnequalFrameRatePolicy, mixed: Bool) {
        self.controller = controller
        self.offset = offset
        self.policy = policy
        self.mixed = mixed
    }
}

extension PsychoFrameController {
    /// Replaces the open media with `source` and, with `preservingTime`, lands on the same frame index
    /// (or time) and keeps playing if it was (requires ``PsychoFrameCapability/sourceSwap``). Returns the probe of `source`.
    @discardableResult
    public func swapSource(to source: MediaSource, preservingTime: Bool = true) async throws -> MediaProbeResult {
        try await swapSource(to: source, preservingTime: preservingTime, offset: .none)
    }

    /// Swaps sources and maps the preserved coordinate onto the replacement timeline.
    @discardableResult
    public func swapSource(to source: MediaSource, preservingTime: Bool = true,
                           offset: ComparisonOffset) async throws -> MediaProbeResult {
        try requireCapability(.sourceSwap)
        metalSession?.advance(playing: playbackState == .playing)
        cancelActiveRange()
        let previous = engine
        let probe = try await PsychoFrameTools.probe(source)
        guard previous === engine else { throw CancellationError() }
        let position = clock.currentTime
        let index = currentFrameIndex
        let playing = playbackState == .playing
        try await open(source)
        if preservingTime {
            let target: CMTime
            if offset == .none {
                let entry = index.flatMap { packetIndex?.entry(atFrameIndex: $0) }
                target = entry.flatMap { packetIndex?.rationalTime(for: $0).cmTime } ?? position
            } else {
                guard let time = RationalTime(comparisonTime: position),
                      let mapped = offset.mapLeaderToFollower(pts: time, frameIndex: index) else { throw ComparisonFailure.unmatchedGap }
                target = try await mappedTime(mapped)
            }
            if target.isNumeric { try await seek(max(.zero, target)) }
        }
        if playing { await play() }
        return probe
    }

    /// Enable clock sync on the master. A follower may itself drive other players.
    public func attachFollower(_ follower: PsychoFrameController) {
        attachFollower(follower, offset: .none)
    }

    /// Attaches a mapped follower. Exact operations use the first attached follower.
    public func attachFollower(_ follower: PsychoFrameController, offset: ComparisonOffset,
                               unequalFrameRatePolicy: UnequalFrameRatePolicy = .nearestPresentationTime,
                               allowMixedDecodePaths: Bool = false) {
        guard configuration.isEnabled(.clockSync), !follower.reaches(self), !reaches(follower) else { return }
        followers.append(FollowerLink(follower, offset: offset, policy: unequalFrameRatePolicy, mixed: allowMixedDecodePaths))
        Task { [weak self] in await self?.syncFollowers(force: true) }
    }

    /// Replaces the active mapping and immediately resynchronizes attached followers.
    public func updateComparisonOffset(_ offset: ComparisonOffset) async {
        guard !followers.isEmpty else { return }
        atomicToken = nil
        metalSession?.advance(playing: playbackState == .playing)
        for link in followers { link.offset = offset }
        await syncFollowers(force: true)
    }

    private func mappedTime(_ position: FollowerPosition) async throws -> CMTime {
        if position.frameIndex == nil && position.frameOffset == 0 { return position.pts.cmTime }
        guard let index = await waitForPacketIndex(), let entry = index.resolve(position, policy: .nearest)
        else { throw ComparisonFailure.outOfRange }
        return index.rationalTime(for: entry).cmTime
    }

    /// Stops driving `follower` from this controller's clock.
    public func detachFollower(_ follower: PsychoFrameController) {
        if followers.contains(where: { $0.controller === follower }) {
            atomicToken = nil
            metalSession?.advance(playing: playbackState == .playing)
        }
        followers.removeAll { $0.controller == nil || $0.controller === follower }
        syncRevision &+= 1
        if followers.isEmpty {
            syncTask?.cancel()
            syncTask = nil
        }
    }

    private func reaches(_ other: PsychoFrameController) -> Bool {
        self === other || followers.contains { $0.controller?.reaches(other) == true }
    }

    func syncFollowers(force: Bool = false) async {
        guard !followers.isEmpty, atomicToken == nil else { return }
        followers.removeAll { $0.controller == nil }
        syncRevision &+= 1
        let revision = syncRevision
        let playing = playbackState == .playing
        if !playing || followers.isEmpty {
            syncTask?.cancel()
            syncTask = nil
        } else if syncTask == nil {
            syncTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(10)) }
                    catch { return }
                    guard self != nil else { return }
                    if self?.playbackState == .playing { await self?.syncFollowers() }
                }
            }
        }
        guard opening == nil, engine != nil else { return }
        for link in followers {
            guard revision == syncRevision else { return }
            guard let follower = link.controller, follower.mediaInfo != nil else { continue }
            let position = clock.currentTime
            guard let pts = RationalTime(comparisonTime: position),
                  let mapped = link.offset.mapLeaderToFollower(pts: pts, frameIndex: currentFrameIndex),
                  let target = try? await follower.mappedTime(mapped), target >= .zero else {
                guard revision == syncRevision else { return }
                if follower.playbackState == .playing { await follower.pause() }
                continue
            }
            guard revision == syncRevision else { return }
            let speed = rate * mapped.speedRatio
            if speed != follower.rate { await follower.setRate(speed) }
            guard revision == syncRevision else { return }
            // A drift correction can be between seek submission and landing. Pausing the
            // engine also clears its resume-after-seek intent during that interval.
            if !playing { await follower.pause() }
            guard revision == syncRevision else { return }
            if target.isNumeric, force || abs((target - follower.clock.currentTime).seconds) > 0.025 {
                do { try await follower.seek(target) } catch { continue }
            }
            guard revision == syncRevision else { return }
            if playing, follower.playbackState != .playing { await follower.play() }
        }
    }
}

/// Which decoder supplied a reference frame.
public enum ComparisonSlot: Sendable, Hashable {
    /// Primary timeline.
    case leader
    /// Mapped timeline.
    case follower
}

/// A synchronization request could not produce both reference pictures.
public enum ComparisonFailure: Error, Sendable, Hashable {
    /// The requested span has no corresponding footage.
    case unmatchedGap
    /// The requested ordinal or time lies outside the source.
    case outOfRange
    /// No picture satisfies the requested timestamp rule.
    case missingFrame
    /// A decoder, texture allocation or resource reservation failed.
    case decodeFailure
    /// The selected policies cannot produce compatible pictures.
    case incompatibleDecodePaths
}

/// Atomic reference publication, independent of real-time drift correction.
public enum ReferenceComparisonResult: Sendable {
    /// Both pictures are available. Delta is follower minus mapped target. For explicit mixed pairs
    /// the path is the leader's path and each frame retains its own path.
    case paired(leader: TappedMetalFrame, follower: TappedMetalFrame, token: ComparisonSyncToken,
                decodePath: ActiveDecodePath, timingDelta: RationalTime, matchPolicy: FrameMatchPolicy)
    /// The request failed. A partial result is never suitable for a difference image.
    case unresolved(leader: TappedMetalFrame?, follower: TappedMetalFrame?, token: ComparisonSyncToken,
                    reason: ComparisonFailure)
}

/// Thread-safe, bounded rendezvous for the latest request and decoder instances.
public final class ReferenceComparisonPairer: Sendable {
    private struct State {
        let token: ComparisonSyncToken
        let leaderID: UUID
        let followerID: UUID
        let policy: FrameMatchPolicy
        let target: RationalTime?
        var leader: [ActiveDecodePath: TappedMetalFrame] = [:]
        var follower: [ActiveDecodePath: TappedMetalFrame] = [:]
        var emitted: Set<ActiveDecodePath> = []
        var finished = false
    }

    private let state = Mutex<State?>(nil)
    /// Whether an unmatched path can use a picture from another decode path.
    public let allowMixedDecodePaths: Bool

    /// Creates an empty rendezvous. Mixed comparisons require explicit consent.
    public init(allowMixedDecodePaths: Bool = false) { self.allowMixedDecodePaths = allowMixedDecodePaths }

    /// Starts a newer request, releasing all pictures retained for its predecessor.
    public func begin(_ token: ComparisonSyncToken, leaderDecoderID: UUID, followerDecoderID: UUID,
                      matchPolicy: FrameMatchPolicy = .exact, targetPTS: RationalTime? = nil) {
        state.withLock { current in
            if let old = current, old.token.syncGenerationID >= token.syncGenerationID { return }
            current = State(token: token, leaderID: leaderDecoderID, followerID: followerDecoderID,
                            policy: matchPolicy, target: targetPTS)
        }
    }

    /// Accepts one picture. Stale, incomplete or duplicate results return nil.
    public func submit(_ frame: TappedMetalFrame, slot: ComparisonSlot) -> ReferenceComparisonResult? {
        state.withLock { value in
            guard var current = value, !current.finished,
                  frame.syncGenerationID == current.token.syncGenerationID, frame.requestID == current.token.requestID,
                  frame.decoderInstanceID == (slot == .leader ? current.leaderID : current.followerID)
            else { return nil }
            defer { value = current }
            let path = frame.decodePath
            if slot == .leader { current.leader[path] = frame } else { current.follower[path] = frame }
            let a = current.leader[path] ?? (allowMixedDecodePaths ? current.leader.values.first : nil)
            let b = current.follower[path] ?? (allowMixedDecodePaths ? current.follower.values.first : nil)
            guard let a, let b, current.emitted.insert(path).inserted,
                  let delta = RationalTime(comparisonTime: b.pts.cmTime - (current.target ?? a.pts).cmTime)
            else { return nil }
            if !allowMixedDecodePaths {
                current.leader[path] = nil
                current.follower[path] = nil
            }
            if a.decodePath == .softwareRaw && b.decodePath == .softwareRaw {
                current.finished = true
                current.leader.removeAll()
                current.follower.removeAll()
            }
            return .paired(leader: a, follower: b, token: current.token, decodePath: a.decodePath,
                           timingDelta: delta, matchPolicy: current.policy)
        }
    }

    /// Terminates the current request explicitly, ignoring stale failures.
    public func unresolved(_ token: ComparisonSyncToken, reason: ComparisonFailure) -> ReferenceComparisonResult? {
        state.withLock { value in
            guard let current = value, current.token == token, !current.finished else { return nil }
            value?.finished = true
            value?.leader.removeAll()
            value?.follower.removeAll()
            return .unresolved(leader: current.leader.values.first, follower: current.follower.values.first,
                               token: token, reason: reason)
        }
    }
}

// Both video queues feed a single ordered publication queue. Invalidation also suppresses queued results.
final class ComparisonDelivery: Sendable {
    private let queue = DispatchQueue(label: "PsychoFrame.comparison")
    private let cancelled = Mutex(false)
    private let pairer: ReferenceComparisonPairer
    private let token: ComparisonSyncToken
    private let handler: @Sendable (ReferenceComparisonResult) -> Void

    init(token: ComparisonSyncToken, leader: UUID, follower: UUID, policy: FrameMatchPolicy, target: RationalTime,
         mixed: Bool, handler: @escaping @Sendable (ReferenceComparisonResult) -> Void) {
        self.token = token
        self.handler = handler
        pairer = .init(allowMixedDecodePaths: mixed)
        pairer.begin(token, leaderDecoderID: leader, followerDecoderID: follower, matchPolicy: policy, targetPTS: target)
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        _ = pairer.unresolved(token, reason: .missingFrame)
    }

    func fail(_ reason: ComparisonFailure) {
        queue.async { [self] in
            if let event = pairer.unresolved(token, reason: reason), !cancelled.withLock({ $0 }) { handler(event) }
        }
    }

    func submit(_ frame: TappedMetalFrame, slot: ComparisonSlot) {
        queue.async { [self] in
            if let event = pairer.submit(frame, slot: slot), !cancelled.withLock({ $0 }) { handler(event) }
        }
    }
}

extension PsychoFrameController {
    /// Installs the leader's reference callback. Successful pairs arrive on a serial comparison queue.
    public func setReferenceComparisonHandler(_ handler: (@Sendable (ReferenceComparisonResult) -> Void)?) throws {
        try requireCapability(.dualSourceMetalTap)
        comparisonHandler = handler
    }

    /// Steps the first linked pair by a signed leader ordinal, without clamping either slot.
    /// Both controllers need a packet index and GOP cache. Enable both Metal taps for paired results.
    @discardableResult
    public func stepBoth(delta: Int) async throws -> ComparisonSyncToken {
        try await synchronizeReferences(delta: delta, time: nil, exact: true, policy: nil)
    }

    /// Seeks both slots. Exact seeks require a leader timestamp hit. Otherwise the match rule also
    /// selects the leader picture. An omitted rule uses the link's unequal-rate policy.
    @discardableResult
    public func seekBoth(to time: CMTime, exact: Bool = true,
                         matchPolicy: FrameMatchPolicy? = nil) async throws -> ComparisonSyncToken {
        try await synchronizeReferences(delta: nil, time: time, exact: exact, policy: matchPolicy)
    }

    /// Seeks both normalized timelines from a rational leader coordinate.
    @discardableResult
    public func seekBoth(to pts: RationalTime, exact: Bool = true,
                         matchPolicy: FrameMatchPolicy? = nil) async throws -> ComparisonSyncToken {
        try await seekBoth(to: pts.cmTime, exact: exact, matchPolicy: matchPolicy)
    }

    private func synchronizeReferences(delta: Int?, time: CMTime?, exact: Bool,
                                       policy requested: FrameMatchPolicy?) async throws -> ComparisonSyncToken {
        try requireCapability(.clockSync)
        guard let link = followers.first(where: { $0.controller != nil }), let other = link.controller,
              let left = engine, let right = other.engine else { throw EngineError.notOpen }
        for player in [self, other] {
            try player.requireCapability(.packetIndex)
            if !player.configuration.ringBufferEnabled { try player.requireCapability(.gopRingBuffer) }
        }
        if comparisonHandler != nil { try other.requireCapability(.dualSourceMetalTap) }
        let token = ComparisonSyncToken.next()
        let policy = requested ?? link.policy.matchPolicy
        let handler = comparisonHandler
        for player in [self, other] {
            player.syncRevision &+= 1
            player.syncTask?.cancel()
            player.syncTask = nil
            player.cancelActiveRange()
            player.cancelCoalescedSeek()
            player.atomicToken = token
            player.metalSession?.advance(token)
        }
        defer {
            if atomicToken == token { atomicToken = nil }
            if other.atomicToken == token { other.atomicToken = nil }
        }
        func validate() throws {
            try Task.checkCancellation()
            guard atomicToken == token, other.atomicToken == token, engine === left, other.engine === right
            else { throw CancellationError() }
        }
        do {
            async let pauseLeft: Void = left.pause()
            async let pauseRight: Void = right.pause()
            _ = await (pauseLeft, pauseRight)
            try validate()
            await updateState(from: left)
            await other.updateState(from: right)
            try validate()
            guard let a = await waitForPacketIndex(), let b = await other.waitForPacketIndex() else {
                throw ComparisonFailure.missingFrame
            }
            try validate()
            let leader: VideoPacketEntry
            if let delta, let current = currentFrameIndex {
                guard let entry = a.entry(atFrameIndex: Int(clamping: Int128(current) + Int128(delta)))
                else { throw ComparisonFailure.outOfRange }
                leader = entry
            } else {
                guard let time, let pts = RationalTime(comparisonTime: time),
                      let entry = a.match(pts: pts, policy: exact ? .exact : policy)
                else { throw ComparisonFailure.missingFrame }
                leader = entry
            }
            guard let mapped = link.offset.mapLeaderToFollower(pts: a.rationalTime(for: leader), frameIndex: leader.frameIndex)
            else { throw ComparisonFailure.unmatchedGap }
            guard let follower = b.resolve(mapped, policy: policy) else {
                throw (policy == .exact && mapped.frameIndex == nil ? ComparisonFailure.missingFrame : .outOfRange)
            }
            async let first = referenceEntry(leader, index: a, token: token)
            async let second = other.referenceEntry(follower, index: b, token: token)
            let (x, y) = try await (first, second)
            try validate()
            async let shownLeft = left.presentCachedFrame(x.decoded)
            async let shownRight = right.presentCachedFrame(y.decoded)
            let states = await (shownLeft, shownRight)
            try validate()
            guard let l = states.0, let r = states.1 else { throw ComparisonFailure.decodeFailure }
            playbackState = l
            other.playbackState = r
            activeFrameRawPTS = x.pts.rawPTS
            other.activeFrameRawPTS = y.pts.rawPTS
            let leaderFrame = x.makeTappedFrame(colorOverride: colorOverride)
            let followerFrame = y.makeTappedFrame(colorOverride: other.colorOverride)
            var delivery: ComparisonDelivery?
            if let handler, let m = metalSession, let n = other.metalSession {
                let leftPolicy: DecoderPolicy = leaderFrame.decoderKind == .software ? .forceSoftwareRaw : m.policy
                let rightPolicy: DecoderPolicy = followerFrame.decoderKind == .software ? .forceSoftwareRaw : n.policy
                if !link.mixed && Set([leftPolicy, rightPolicy]) == [.forceSoftwareRaw, .automatic] {
                    throw ComparisonFailure.incompatibleDecodePaths
                }
                let target = mapped.frameIndex != nil || mapped.frameOffset != 0 ? y.pts : mapped.pts
                delivery = .init(token: token, leader: m.decoderID, follower: n.decoderID, policy: policy,
                                 target: target, mixed: link.mixed, handler: handler)
            }
            metalSession?.stopped(leaderFrame, token: token, comparison: delivery)
            other.metalSession?.stopped(followerFrame, token: token,
                                         slot: .follower, comparison: delivery)
        } catch {
            try validate()
            let reason = error as? ComparisonFailure ?? .decodeFailure
            guard let handler else { throw reason }
            handler(.unresolved(leader: nil, follower: nil, token: token, reason: reason))
        }
        return token
    }
}
