import AVFoundation
import ReelCore
import ReelEngine

/// Errors from timeline, capture and audio tools.
public enum TimelineError: Error, Equatable, Sendable {
    /// The call needs a capability that is not enabled in ``PsychoFrameConfiguration``.
    case disabled(PsychoFrameCapability)
    /// An argument is out of range or not finite.
    case invalidArgument
    /// The requested track does not exist or has the wrong type.
    case invalidTrack
}

extension RationalTime {
    /// Exact time from milliseconds, in nanosecond ticks. Non-representable input gives an invalid time.
    public init(milliseconds: Double) {
        if let ticks = Int64(exactly: (milliseconds * 1_000_000).rounded()) {
            self.init(rawPTS: ticks, timebase: Rational(1, 1_000_000_000))
        } else {
            self.init(rawPTS: 0, timebase: Rational(0, 1))
        }
    }
}

extension Duration {
    var interval: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

/// Half-open interval on the normalized video timeline.
public struct PlaybackRange: Sendable, Hashable {
    /// Inclusive start.
    public let start: RationalTime
    /// Exclusive end.
    public let end: RationalTime

    /// Creates a range from exact times.
    public init(start: RationalTime, end: RationalTime) {
        self.start = start
        self.end = end
    }

    /// Creates a range from milliseconds on the normalized timeline.
    public init(startMs: Double, endMs: Double) {
        self.init(start: .init(milliseconds: startMs), end: .init(milliseconds: endMs))
    }

    func validate() throws {
        guard start.cmTime.isNumeric, end.cmTime.isNumeric, start.cmTime >= .zero,
              end.cmTime > start.cmTime else { throw ClipExportError.invalidRange }
    }
}

@MainActor
final class RangeSession {
    let start: CMTime
    let end: CMTime
    let loop: Bool
    let completion: (@MainActor @Sendable () -> Void)?
    var observer: Any?
    weak var synchronizer: AVSampleBufferRenderSynchronizer?
    var pass = 0

    init(range: PlaybackRange, preRoll: Duration, loop: Bool, completion: (@MainActor @Sendable () -> Void)?) {
        let lead = min(range.start.cmTime.seconds, max(0, preRoll.interval))
        start = max(.zero, range.start.cmTime - CMTime(seconds: lead, preferredTimescale: 1_000_000_000))
        end = range.end.cmTime
        self.loop = loop
        self.completion = completion
    }
}

extension PsychoFrameController {
    func requireCapability(_ capability: PsychoFrameCapability) throws {
        guard configuration.isEnabled(capability) else { throw TimelineError.disabled(capability) }
    }

    /// Plays `range` once, or repeatedly with `loop`, starting `preRoll` early for context
    /// (requires ``PsychoFrameCapability/boundedRangePlayback``). `onComplete` runs when a non-looping pass ends.
    /// Pausing, seeking or opening media ends the range.
    public func playRange(
        _ range: PlaybackRange, preRoll: Duration = .zero, loop: Bool = false,
        onComplete: (@MainActor @Sendable () -> Void)? = nil
    ) async throws {
        try requireCapability(.boundedRangePlayback)
        try range.validate()
        guard engine != nil, opening == nil else { throw EngineError.notOpen }
        if let duration = mediaInfo?.duration, range.start.cmTime.seconds >= duration.seconds {
            throw ClipExportError.invalidRange
        }
        cancelActiveRange()
        let session = RangeSession(range: range, preRoll: preRoll, loop: loop, completion: onComplete)
        activeRange = session
        do {
            try await startRange(session)
        } catch {
            if activeRange === session { cancelActiveRange() }
            throw error
        }
    }

    /// Disarm the boundary without changing the current transport state.
    public func cancelActiveRange() {
        if let session = activeRange, let observer = session.observer {
            (session.synchronizer ?? engine?.synchronizer)?.removeTimeObserver(observer)
            session.observer = nil
            session.synchronizer = nil
        }
        activeRange = nil
    }

    private func startRange(_ session: RangeSession) async throws {
        try await seekTransport(session.start)
        try Task.checkCancellation()
        guard activeRange === session, let engine else { throw CancellationError() }
        session.pass &+= 1
        let pass = session.pass
        let boundary = NSValue(time: clock.origin + session.end)
        session.synchronizer = engine.synchronizer
        session.observer = engine.synchronizer.addBoundaryTimeObserver(forTimes: [boundary], queue: .main) {
            @Sendable [weak self, weak session] in
            Task { @MainActor in
                if let session, session.pass == pass { await self?.rangeEnded(session) }
            }
        }
        if playbackState != .playing && playbackState != .seeking { await play() }
        guard activeRange === session, self.engine === engine else { return }
        // A very short range can cross B while an already-playing seek is landing.
        if clock.currentTime >= session.end {
            Task { [weak self, weak session] in
                if let session, session.pass == pass { await self?.rangeEnded(session) }
            }
        }
    }

    func rangeEnded(_ session: RangeSession) async {
        guard activeRange === session, let observer = session.observer, let engine else { return }
        session.observer = nil
        (session.synchronizer ?? engine.synchronizer).removeTimeObserver(observer)
        session.synchronizer = nil
        // Reel can signal EOF up to 20 ms early. A truncated source that never
        // reached the requested interval must not trigger its completion.
        if playbackState == .ended, clock.currentTime.seconds + 0.020 < session.end.seconds {
            activeRange = nil
            await syncFollowers()
            return
        }
        do {
            if session.loop {
                try await startRange(session)
                return
            }
            await pauseTransport()
            guard activeRange === session else { return }
            if playbackState != .ended { try await seekTransport(session.end) }
            guard activeRange === session else { return }
            activeRange = nil
            session.completion?()
        } catch {
            if activeRange === session { cancelActiveRange() }
        }
    }

    func resetTimeline() {
        cancelActiveRange()
        syncRevision &+= 1
        syncTask?.cancel()
        syncTask = nil
        audioRevision &+= 1
        peakTask?.cancel()
        peakTask = nil
        audioPeaks = nil
        externalAudioSource = nil
        burstPlayer?.stop()
        burstPlayer = nil
    }
}
