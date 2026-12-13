import CoreMedia
import Foundation
import ReelCore
import ReelEngine

extension PsychoFrameController {
    /// Total duration of the open media in seconds, or `nil` when nothing is open or unknown.
    public var durationSeconds: Double? {
        if let duration = mediaInfo?.duration?.seconds, duration.isFinite, duration > 0 {
            return duration
        }
        guard let packetIndex,
              let last = packetIndex.entries.last,
              packetIndex.timebase.num > 0,
              packetIndex.timebase.den > 0 else { return nil }
        let spanTicks = max(0, (last.pts - packetIndex.startTimePTS) + max(0, last.duration))
        let seconds = Double(spanTicks) * Double(packetIndex.timebase.num) / Double(packetIndex.timebase.den)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// Seeks on the normalized timeline. When `exact` is `false`, uses keyframe-fast scrub preview
    /// while keeping subtitles synced to the requested pointer timestamp.
    public func seek(to time: CMTime, exact: Bool = true) async throws {
        cancelActiveRange()
        if exact {
            try await seekTransport(time)
        } else {
            try await scrubTransport(time)
        }
    }

    /// Seeks relative to the active timeline position (or the latest pending seek target during rapid
    /// repeated jumps), clamped cleanly to `[0, duration]`.
    public func seek(bySeconds delta: Double, exact: Bool = true) async throws {
        guard engine != nil, opening == nil else { throw EngineError.notOpen }
        guard delta.isFinite else { throw EngineError.openFailed("Invalid seek delta") }
        let base = pendingSeekTargetSeconds ?? currentTimelineSeconds()
        let target = clampTimelineSeconds(base + delta)
        try await seek(to: Self.microsecondTime(forSeconds: target), exact: exact)
    }

    /// Seeks to the previous, next, or nearest video keyframe using `VideoPacketIndex` when enabled,
    /// falling back to the engine's container keyframe index otherwise.
    public func seekToKeyframe(direction: KeyframeSearchDirection) async throws {
        guard let engine, opening == nil else { throw EngineError.notOpen }
        guard mediaInfo?.videoStreamIndex != nil else { throw EngineError.noPlayableStream }
        let target: CMTime?
        if let packetIndex, !packetIndex.keyframeIndices.isEmpty {
            target = keyframeTargetTime(in: packetIndex, direction: direction)
        } else {
            let index = await engine.keyframeIndex
            guard self.engine === engine, opening == nil else { throw CancellationError() }
            target = keyframeTargetTime(in: index, direction: direction)
        }
        guard let target else { return }
        try await seek(target)
    }

    /// Schedules a coalesced seek on the normalized timeline so rapid scrubber drags and jump bursts
    /// supersede in-flight work cleanly without stalling, flashing stale frames, or breaking audio
    /// and subtitle resync.
    public func seekCoalesced(to time: CMTime, exact: Bool = true) {
        guard engine != nil, opening == nil, time.isNumeric else { return }
        cancelActiveRange()
        let clamped = clampTimelineTime(time)
        cancelIndexing()
        seekRevision &+= 1
        let revision = seekRevision
        pendingCoalescedSeek = (clamped, exact)
        pendingSeekTargetSeconds = clamped.seconds
        coalescedSeekTask?.cancel()
        coalescedSeekTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runCoalescedSeek(revision: revision)
        }
    }

    // MARK: - Internal Coalescing & Helpers

    func beginSeekGeneration(targetSeconds: Double?, cancelCoalescedTask: Bool = true) -> UInt64 {
        cancelIndexing()
        seekRevision &+= 1
        if cancelCoalescedTask {
            coalescedSeekTask?.cancel()
            coalescedSeekTask = nil
            pendingCoalescedSeek = nil
        }
        pendingSeekTargetSeconds = targetSeconds
        return seekRevision
    }

    func cancelCoalescedSeek() {
        seekRevision &+= 1
        coalescedSeekTask?.cancel()
        coalescedSeekTask = nil
        pendingCoalescedSeek = nil
        pendingSeekTargetSeconds = nil
    }

    func clampedSecondsIfValid(_ time: CMTime) -> Double? {
        guard time.isNumeric, time.seconds.isFinite else { return nil }
        return clampTimelineSeconds(time.seconds)
    }

    func currentTimelineSeconds() -> Double {
        if playbackState != .playing, let raw = activeFrameRawPTS {
            let ms = RationalTime(rawPTS: raw, startPTS: streamStartPTS, timebase: streamTimebase).milliseconds
            if ms.isFinite { return max(0, ms / 1_000.0) }
        }
        let t = clock.currentTime
        guard t.isNumeric, t.seconds.isFinite else { return 0 }
        return max(0, t.seconds)
    }

    func clampTimelineSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        let clampedLow = max(0, seconds)
        if let duration = durationSeconds {
            return min(clampedLow, duration)
        }
        return clampedLow
    }

    func clampTimelineTime(_ time: CMTime) -> CMTime {
        guard time.isNumeric else { return .zero }
        let clamped = clampTimelineSeconds(time.seconds)
        return Self.microsecondTime(forSeconds: clamped)
    }

    private static func microsecondTime(forSeconds seconds: Double) -> CMTime {
        guard seconds.isFinite else { return .zero }
        let clamped = max(0, seconds)
        let scaled = (clamped * 1_000_000.0).rounded()
        guard scaled.isFinite else { return .zero }
        return CMTime(value: Int64(clamping: Int128(scaled)), timescale: 1_000_000)
    }

    private func runCoalescedSeek(revision: UInt64) async {
        guard seekRevision == revision, !Task.isCancelled else { return }
        guard let request = pendingCoalescedSeek else { return }
        pendingCoalescedSeek = nil
        if request.exact {
            do {
                try await seekTransport(request.time, revision: revision)
            } catch {
                // Superseded seeks throw CancellationError; ignore in fire-and-forget coalesced path.
            }
        } else {
            await performCoalescedScrub(request.time, revision: revision)
        }
        if seekRevision == revision {
            startIndexing(afterSeek: true)
            coalescedSeekTask = nil
        }
    }

    private func performCoalescedScrub(_ time: CMTime, revision: UInt64) async {
        burstPlayer?.stop()
        guard let engine, opening == nil else { return }
        guard let target = MediaTime(CMTimeAdd(clock.origin, time)) else { return }
        ringBuffer?.evictAll()
        activeFrameRawPTS = nil
        await engine.seek(.scrub(target))
        guard self.engine === engine, seekRevision == revision, !Task.isCancelled else { return }
        await updateState(from: engine)
        guard self.engine === engine, seekRevision == revision, !Task.isCancelled else { return }
        if subtitleEngine != nil {
            let ms = max(0, Int64((time.seconds * 1_000.0).rounded(.down)))
            await refreshActiveSubtitles(atMsOverride: ms)
        }
    }

    private func scrubTransport(_ time: CMTime) async throws {
        let revision = beginSeekGeneration(targetSeconds: clampedSecondsIfValid(time))
        defer { if seekRevision == revision { startIndexing(afterSeek: true) } }
        burstPlayer?.stop()
        guard let engine, opening == nil else { throw EngineError.notOpen }
        guard time.isNumeric else { throw EngineError.openFailed("Invalid seek time") }
        let clamped = clampTimelineTime(time)
        guard let target = MediaTime(CMTimeAdd(clock.origin, clamped)) else {
            throw EngineError.openFailed("Invalid seek time")
        }
        try Task.checkCancellation()
        ringBuffer?.evictAll()
        activeFrameRawPTS = nil
        let report = await engine.seekAndWait(.scrub(target))
        guard self.engine === engine, seekRevision == revision else { throw CancellationError() }
        if let report, report.cancelled { throw CancellationError() }
        await updateState(from: engine)
        guard self.engine === engine, seekRevision == revision else { throw CancellationError() }
        if subtitleEngine != nil {
            let ms = max(0, Int64((clamped.seconds * 1_000.0).rounded(.down)))
            await refreshActiveSubtitles(atMsOverride: ms)
        }
    }

    private func keyframeTargetTime(in packetIndex: VideoPacketIndex, direction: KeyframeSearchDirection) -> CMTime? {
        guard !packetIndex.keyframeIndices.isEmpty else { return nil }
        let anchorPTS = resolvedKeyframeAnchorPTS(in: packetIndex)
        switch direction {
        case .forward:
            let searchPTS = anchorPTS < Int64.max ? anchorPTS + 1 : anchorPTS
            guard let entry = packetIndex.nearestKeyframe(toPTS: searchPTS, direction: .forward) else { return nil }
            return packetIndex.rationalTime(for: entry).cmTime
        case .backward:
            let cutoffPTS: Int64
            if playbackState == .playing, pendingSeekTargetSeconds == nil,
               packetIndex.timebase.num > 0, packetIndex.timebase.den > 0 {
                let rewindTicks = Int64(clamping: Int128(
                    (0.150 * Double(packetIndex.timebase.den) / Double(packetIndex.timebase.num)).rounded()
                ))
                cutoffPTS = max(packetIndex.startTimePTS, Int64(clamping: Int128(anchorPTS) - Int128(rewindTicks)))
            } else {
                cutoffPTS = anchorPTS
            }
            let searchPTS = cutoffPTS > Int64.min ? cutoffPTS - 1 : cutoffPTS
            if let prev = packetIndex.nearestKeyframe(toPTS: searchPTS, direction: .backward) {
                return packetIndex.rationalTime(for: prev).cmTime
            }
            let first = packetIndex.entries[packetIndex.keyframeIndices[0]]
            guard anchorPTS > first.pts else { return nil }
            return packetIndex.rationalTime(for: first).cmTime
        case .nearest:
            guard let entry = packetIndex.nearestKeyframe(toPTS: anchorPTS, direction: .nearest) else { return nil }
            return packetIndex.rationalTime(for: entry).cmTime
        }
    }

    private func resolvedKeyframeAnchorPTS(in packetIndex: VideoPacketIndex) -> Int64 {
        if let pending = pendingSeekTargetSeconds,
           packetIndex.timebase.num > 0, packetIndex.timebase.den > 0 {
            let delta = (pending * Double(packetIndex.timebase.den)) / Double(packetIndex.timebase.num)
            if delta.isFinite {
                return Int64(clamping: Int128(packetIndex.startTimePTS) + Int128(delta.rounded()))
            }
        }
        if playbackState != .playing, let active = activeFrameRawPTS {
            return active
        }
        if let ticks = packetIndex.ticks(forRawCMTime: clock.rawTime) {
            return ticks
        }
        return packetIndex.startTimePTS
    }

    private func keyframeTargetTime(in keyframeIndex: KeyframeIndex, direction: KeyframeSearchDirection) -> CMTime? {
        guard !keyframeIndex.isEmpty else { return nil }
        let anchorSeconds = pendingSeekTargetSeconds ?? currentTimelineSeconds()
        let anchorTime = CMTimeAdd(clock.origin, Self.microsecondTime(forSeconds: anchorSeconds))
        guard let anchorMedia = MediaTime(anchorTime) else { return nil }

        func normalized(_ pts: MediaTime) -> CMTime {
            let delta = CMTimeSubtract(CMTime(value: pts.microseconds, timescale: 1_000_000), clock.origin)
            return delta.seconds < 0 ? .zero : delta
        }

        switch direction {
        case .forward:
            guard let next = keyframeIndex.next(after: anchorMedia) else { return nil }
            return normalized(next.pts)
        case .backward:
            let cutoff = (playbackState == .playing && pendingSeekTargetSeconds == nil)
                ? (anchorMedia - .milliseconds(150))
                : anchorMedia
            if let prev = keyframeIndex.previous(before: cutoff) {
                return normalized(prev.pts)
            }
            if let first = keyframeIndex.first, anchorMedia > first.pts {
                return normalized(first.pts)
            }
            return nil
        case .nearest:
            let before = keyframeIndex.entry(atOrBefore: anchorMedia)
            let after = keyframeIndex.next(after: anchorMedia)
            switch (before, after) {
            case (let lhs?, let rhs?):
                let prevDist = anchorMedia.microseconds - lhs.pts.microseconds
                let nextDist = rhs.pts.microseconds - anchorMedia.microseconds
                return normalized(prevDist <= nextDist ? lhs.pts : rhs.pts)
            case (let lhs?, nil):
                return normalized(lhs.pts)
            case (nil, let rhs?):
                return normalized(rhs.pts)
            case (nil, nil):
                return nil
            }
        }
    }
}
