import CoreMedia
import ReelCore
import ReelEngine

@MainActor
final class FollowerLink {
    weak var controller: PsychoFrameController?
    init(_ controller: PsychoFrameController) { self.controller = controller }
}

extension PsychoFrameController {
    /// Replaces the open media with `source` and, with `preservingTime`, lands on the same frame index
    /// (or time) and keeps playing if it was (requires ``PsychoFrameCapability/sourceSwap``). Returns the probe of `source`.
    @discardableResult
    public func swapSource(to source: MediaSource, preservingTime: Bool = true) async throws -> MediaProbeResult {
        try requireCapability(.sourceSwap)
        cancelActiveRange()
        let previous = engine
        let probe = try await PsychoFrameTools.probe(source)
        guard previous === engine else { throw CancellationError() }
        let position = clock.currentTime
        let index = currentFrameIndex
        let playing = playbackState == .playing
        try await open(source)
        if preservingTime {
            let entry = index.flatMap { packetIndex?.entry(atFrameIndex: $0) }
            let target = entry.flatMap { packetIndex?.rationalTime(for: $0).cmTime } ?? position
            if target.isNumeric { try await seek(max(.zero, target)) }
        }
        if playing { await play() }
        return probe
    }

    /// Enable clock sync on the master. A follower may itself drive other players.
    public func attachFollower(_ follower: PsychoFrameController) {
        guard configuration.isEnabled(.clockSync), !follower.reaches(self), !reaches(follower) else { return }
        followers.append(FollowerLink(follower))
        Task { [weak self] in await self?.syncFollowers(force: true) }
    }

    /// Stops driving `follower` from this controller's clock.
    public func detachFollower(_ follower: PsychoFrameController) {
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
        guard !followers.isEmpty else { return }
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
            if rate != follower.rate { await follower.setRate(rate) }
            guard revision == syncRevision else { return }
            // A drift correction can be between seek submission and landing. Pausing the
            // engine also clears its resume-after-seek intent during that interval.
            if !playing { await follower.pause() }
            guard revision == syncRevision else { return }
            let target = clock.currentTime
            if target.isNumeric, force || abs((target - follower.clock.currentTime).seconds) > 0.025 {
                do { try await follower.seek(target) } catch { continue }
            }
            guard revision == syncRevision else { return }
            if playing, follower.playbackState != .playing { await follower.play() }
        }
    }
}
