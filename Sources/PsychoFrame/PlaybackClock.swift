import AVFoundation
import ReelCore
import ReelEngine

/// Clock queries don't invalidate observers of the controller's coarse state.
@MainActor
public final class PlaybackClock {
    private weak var engine: PlaybackEngine?
    private(set) var origin: CMTime = .zero

    /// Synchronizer time in container ticks, before the stream origin is removed.
    public var rawTime: CMTime { engine?.synchronizer.currentTime() ?? .zero }
    /// Time on the normalized timeline that starts at zero.
    public var currentTime: CMTime { CMTimeSubtract(rawTime, origin) }
    /// ``currentTime`` as `MediaTime`, or `nil` while nothing is open.
    public var mediaTime: MediaTime? { engine == nil ? nil : MediaTime(currentTime) }
    /// The synchronizer's current rate: 0 while paused.
    public var effectiveRate: Float { engine?.synchronizer.rate ?? 0 }
    /// Seek generation of the renderer. It increases on every seek and range loop.
    public var generation: UInt64 { get async { await engine?.currentGeneration ?? 0 } }

    /// Convert a host-clock reading using the current synchronizer rate and anchor.
    public func time(atHostTime host: CMTime) -> CMTime {
        guard let engine else { return .invalid }
        let time = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: engine.synchronizer.timebase)
        return CMTimeSubtract(time, origin)
    }

    /// Pull-driven observation. No timer or producer task runs between requests.
    ///
    /// Keep ticks local to a SwiftUI leaf. Pass only the clock to that view,
    /// mount it while media is open and let SwiftUI cancel its task on removal.
    /// The parent and viewport never read the leaf's state.
    ///
    /// ```swift
    /// struct Timecode: View {
    ///     let clock: PlaybackClock
    ///     @State private var seconds = 0.0
    ///
    ///     var body: some View {
    ///         Text(seconds, format: .number.precision(.fractionLength(3)))
    ///             .monospacedDigit()
    ///             .task(id: ObjectIdentifier(clock)) {
    ///                 for await time in clock.times(every: .milliseconds(33)) {
    ///                     seconds = time.seconds
    ///                 }
    ///             }
    ///     }
    /// }
    /// ```
    public func times(every interval: Duration = .milliseconds(100)) -> AsyncStream<MediaTime> {
        AsyncStream(unfolding: { [weak self] in
            do {
                try await Task.sleep(for: max(.milliseconds(1), interval))
                return await self?.mediaTime
            } catch {
                return nil
            }
        })
    }

    func bind(_ engine: PlaybackEngine?, origin: CMTime = .zero) {
        self.engine = engine
        self.origin = origin
    }
}
