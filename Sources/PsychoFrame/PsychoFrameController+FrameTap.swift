import CoreMedia
import CoreVideo
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

extension PsychoFrameController {
    /// Returns a zero-copy native YCbCr snapshot of the active frame, incorporating any per-session
    /// `colorOverride`. Returns `nil` when neither `.gopRingBuffer` nor `.zeroCopyYCbCrFrameTap` is enabled.
    public func currentFrameSnapshot() async -> TappedVideoFrame? {
        guard configuration.ringBufferEnabled, let engine, opening == nil else { return nil }
        if playbackState != .playing, let ringBuffer, let rawPTS = resolvedCurrentRawPTS() {
            if let cached = ringBuffer.entry(matchingRawPTS: rawPTS) {
                return cached.makeTappedFrame(colorOverride: colorOverride)
            }
        }
        guard let shown = await engine.currentShownFrame(),
              let entry = makeRingEntry(from: shown) else { return nil }
        return entry.makeTappedFrame(colorOverride: colorOverride)
    }

    /// Steps forward or backward by `delta` frames.
    ///
    /// When `.gopRingBuffer` or `.zeroCopyYCbCrFrameTap` is enabled:
    /// - Hits inside the decoded GOP ring buffer present in `<5 ms` without re-decoding.
    /// - Steps past buffer bounds refill cleanly around the target frame.
    public func stepFrame(by delta: Int) async throws -> TappedVideoFrame? {
        cancelCoalescedSeek()
        cancelActiveRange()
        atomicToken = nil
        if metalSession != nil, playbackState == .playing { await pause() }
        let token = metalSession?.advance()
        let frame = try await landStep(by: delta)
        if let token, let frame { metalSession?.stopped(frame, token: token) }
        if subtitleEngine != nil {
            await refreshActiveSubtitles()
        }
        if delta != 0 {
            await syncFollowers(force: true)
            if configuration.isEnabled(.frameStepAudioBurst) {
                try await emitStepBurst()
            }
        }
        return frame
    }

    private func landStep(by delta: Int) async throws -> TappedVideoFrame? {
        guard let engine, opening == nil, let info = mediaInfo else { throw EngineError.notOpen }
        guard info.videoStreamIndex != nil else { throw EngineError.noPlayableStream }
        try Task.checkCancellation()

        if playbackState == .playing {
            await pause()
            guard self.engine === engine, opening == nil else { throw CancellationError() }
            try Task.checkCancellation()
        }

        // Zero-cost disabled fallback: seek approximately and return nil.
        guard configuration.ringBufferEnabled, let ringBuffer else {
            if let packetIndex, let currentIdx = currentFrameIndex {
                let targetIdx = max(0, min(packetIndex.count - 1, Int(clamping: Int128(currentIdx) + Int128(delta))))
                let targetTime = packetIndex.rationalTime(for: packetIndex.entries[targetIdx]).cmTime
                try await seek(targetTime)
            } else if delta != 0 {
                let frameSeconds = info.videoStream?.video?.frameDuration?.seconds ?? (1.0 / 30.0)
                let nextSeconds = max(0, clock.currentTime.seconds + Double(delta) * frameSeconds)
                try await seek(CMTime(seconds: nextSeconds, preferredTimescale: 1_000_000))
            }
            return nil
        }

        guard let currentRaw = resolvedCurrentRawPTS() else { return nil }

        // Fast path: cached ring-buffer hit (<5 ms turnaround, zero decode).
        switch ringBuffer.lookupStep(fromRawPTS: currentRaw, delta: delta) {
        case .hit(let entry), .clampedBoundary(let entry):
            let newState = await engine.presentCachedFrame(entry.decoded)
            guard self.engine === engine else { throw CancellationError() }
            if let newState {
                playbackState = newState
            }
            activeFrameRawPTS = entry.pts.rawPTS
            return entry.makeTappedFrame(colorOverride: colorOverride)
        case .miss:
            break
        }

        // Cache miss: refill ring buffer cleanly around target frame.
        let targetRaw = try await refillRingBufferForStep(
            fromRawPTS: currentRaw,
            delta: delta,
            engine: engine,
            ringBuffer: ringBuffer
        )
        guard self.engine === engine, self.ringBuffer === ringBuffer else { throw CancellationError() }

        let resolvedEntry: GOPRingBuffer.Entry?
        if let exact = ringBuffer.entry(matchingRawPTS: targetRaw, tolerance: max(1, estimatedFrameTicks() / 2)) {
            resolvedEntry = exact
        } else {
            switch ringBuffer.lookupStep(fromRawPTS: currentRaw, delta: delta) {
            case .hit(let entry), .clampedBoundary(let entry):
                resolvedEntry = entry
            case .miss:
                resolvedEntry = ringBuffer.entry(matchingRawPTS: targetRaw, tolerance: Int64.max / 4)
            }
        }
        guard let entry = resolvedEntry else { return nil }
        let newState = await engine.presentCachedFrame(entry.decoded)
        guard self.engine === engine else { throw CancellationError() }
        if let newState {
            playbackState = newState
        }
        activeFrameRawPTS = entry.pts.rawPTS
        return entry.makeTappedFrame(colorOverride: colorOverride)
    }

    /// Returns up to `2 * radius + 1` zero-copy `CVPixelBuffer` snapshots centered on `pts`
    /// (or the active frame when `pts` is `nil`), e.g. `radius: 2` for a 5-frame 3:2 pulldown filmstrip.
    /// Returns `[]` when neither `.gopRingBuffer` nor `.zeroCopyYCbCrFrameTap` is enabled.
    public func bufferedFrames(around pts: RationalTime? = nil, radius: Int) async -> [TappedVideoFrame] {
        guard configuration.ringBufferEnabled, let ringBuffer, let engine, opening == nil else { return [] }
        let clampedRadius = min(max(0, radius), ringBuffer.maxFrames - 1)
        guard let anchorRaw = pts?.rawPTS ?? resolvedCurrentRawPTS() else { return [] }

        let cached = ringBuffer.neighborhood(aroundRawPTS: anchorRaw, radius: clampedRadius)
        if cached.complete, !cached.entries.isEmpty {
            return cached.entries.map { $0.makeTappedFrame(colorOverride: colorOverride) }
        }

        do {
            _ = try await refillRingBufferAround(
                anchorRawPTS: anchorRaw,
                minRadius: clampedRadius,
                engine: engine,
                ringBuffer: ringBuffer
            )
        } catch {
            return cached.entries.map { $0.makeTappedFrame(colorOverride: colorOverride) }
        }
        guard self.engine === engine else { return [] }
        let refreshed = ringBuffer.neighborhood(
            aroundRawPTS: anchorRaw,
            radius: clampedRadius,
            tolerance: max(1, estimatedFrameTicks() / 2)
        )
        return refreshed.entries.map { $0.makeTappedFrame(colorOverride: colorOverride) }
    }

    /// Internal test seam for verifying memory-pressure eviction deterministically.
    func simulateMemoryPressureForTesting(_ level: MemoryPressureLevel) {
        ringBuffer?.handleMemoryPressure(level, anchorPTS: activeFrameRawPTS)
    }

    // MARK: - Internal helpers

    func rawPTS(for frame: DecodedFrame) -> Int64? {
        frame.details?.pts
            ?? RationalTime.ticks(frame.presentationTime, in: streamTimebase)
            ?? GOPWindowDecoder.roundedTicks(frame.presentationTime, in: streamTimebase)
    }

    func resolvedCurrentRawPTS() -> Int64? {
        if let activeFrameRawPTS { return activeFrameRawPTS }
        return GOPWindowDecoder.roundedTicks(clock.rawTime, in: streamTimebase)
    }

    func makeRingEntry(from frame: DecodedFrame) -> GOPRingBuffer.Entry? {
        guard let rawPTS = rawPTS(for: frame) else { return nil }
        let durationTicks = frame.details?.duration
            ?? RationalTime.ticks(frame.duration, in: streamTimebase)
            ?? 0
        let pts = RationalTime(rawPTS: rawPTS, startPTS: streamStartPTS, timebase: streamTimebase)
        let duration = durationTicks > 0 ? RationalTime(rawPTS: durationTicks, timebase: streamTimebase) : nil
        let order = Deinterlacer.fieldOrder(of: frame, stream: sourceFieldOrder)
        let metadata = GOPWindowDecoder.buildFrameMetadata(
            frame,
            pts: pts,
            duration: duration,
            fieldOrder: order,
            streamColor: streamColor,
            streamChroma: streamChroma
        )
        return GOPRingBuffer.Entry(
            decoded: frame,
            pts: pts,
            duration: duration,
            metadata: metadata,
            fieldOrder: order,
            byteSize: GOPRingBuffer.byteSize(of: frame.pixelBuffer)
        )
    }

    private func estimatedFrameTicks() -> Int64 {
        if let dur = latestFrameMetadata?.duration?.rawPTS, dur > 0 { return dur }
        if let rate = mediaInfo?.videoStream?.video?.frameRate, rate.isValid, streamTimebase.num > 0 {
            let ticks = av_rescale(Int64(streamTimebase.den), Int64(rate.den), Int64(streamTimebase.num) * Int64(rate.num))
            if ticks > 0 { return ticks }
        }
        return max(1, Int64(streamTimebase.den) / max(1, 30 * Int64(streamTimebase.num)))
    }

    private func offsetPTS(_ pts: Int64, by frames: Int, ticks: Int64) -> Int64 {
        max(streamStartPTS, Int64(clamping: Int128(pts) + Int128(frames) * Int128(ticks)))
    }

    private func refillRingBufferForStep(
        fromRawPTS currentRaw: Int64,
        delta: Int,
        engine: PlaybackEngine,
        ringBuffer: GOPRingBuffer
    ) async throws -> Int64 {
        if let packetIndex, !packetIndex.isEmpty {
            let currentIdx = packetIndex.nearestFrame(toPTS: currentRaw)?.frameIndex ?? 0
            let targetIdx = max(0, min(packetIndex.count - 1, Int(clamping: Int128(currentIdx) + Int128(delta))))
            let targetPTS = packetIndex.entries[targetIdx].pts
            try await refillRingBufferIndexed(
                targetIndex: targetIdx,
                packetIndex: packetIndex,
                engine: engine,
                ringBuffer: ringBuffer
            )
            return targetPTS
        }

        // Unindexed refill: decode a contiguous window spanning both current and estimated target.
        let frameTicks = estimatedFrameTicks()
        let estimatedTarget = offsetPTS(currentRaw, by: delta, ticks: frameTicks)
        let half = max(2, (ringBuffer.maxFrames - 1) / 2)
        var winStart = offsetPTS(estimatedTarget, by: -half, ticks: frameTicks)
        var winEnd = offsetPTS(estimatedTarget, by: max(2, ringBuffer.maxFrames - 1 - half), ticks: frameTicks)
        if delta.magnitude <= ringBuffer.maxFrames {
            winStart = min(winStart, currentRaw)
            winEnd = max(winEnd, currentRaw)
        }
        let decoded = try await decodeWindow(
            windowStartPTS: winStart,
            windowEndPTS: winEnd,
            keyframePTS: nil,
            engine: engine,
            maxFrames: ringBuffer.maxFrames
        )
        let resolvedTargetPTS: Int64
        if let currIdx = decoded.entries.firstIndex(where: { abs($0.pts.rawPTS - currentRaw) <= max(1, frameTicks / 2) }) {
            let targetIdx = max(0, min(decoded.entries.count - 1, Int(clamping: Int128(currIdx) + Int128(delta))))
            resolvedTargetPTS = decoded.entries[targetIdx].pts.rawPTS
        } else if let closest = decoded.entries.min(by: { abs($0.pts.rawPTS - estimatedTarget) < abs($1.pts.rawPTS - estimatedTarget) }) {
            resolvedTargetPTS = closest.pts.rawPTS
        } else {
            resolvedTargetPTS = estimatedTarget
        }
        guard self.engine === engine, self.ringBuffer === ringBuffer, playbackState != .playing else {
            throw CancellationError()
        }
        ringBuffer.replaceWindow(
            decoded.entries,
            anchorPTS: resolvedTargetPTS,
            coversStartOfStream: decoded.coversStartOfStream,
            coversEndOfStream: decoded.coversEndOfStream
        )
        return resolvedTargetPTS
    }

    private func refillRingBufferAround(
        anchorRawPTS: Int64,
        minRadius: Int,
        engine: PlaybackEngine,
        ringBuffer: GOPRingBuffer
    ) async throws -> Int64 {
        if let packetIndex, !packetIndex.isEmpty {
            let centerIdx = packetIndex.nearestFrame(toPTS: anchorRawPTS)?.frameIndex ?? 0
            try await refillRingBufferIndexed(
                targetIndex: centerIdx,
                packetIndex: packetIndex,
                engine: engine,
                ringBuffer: ringBuffer
            )
            return packetIndex.entries[centerIdx].pts
        }

        let frameTicks = estimatedFrameTicks()
        let span = max(min(minRadius, ringBuffer.maxFrames / 2) + 2, (ringBuffer.maxFrames - 1) / 2)
        let winStart = offsetPTS(anchorRawPTS, by: -span, ticks: frameTicks)
        let winEnd = offsetPTS(anchorRawPTS, by: span, ticks: frameTicks)
        let decoded = try await decodeWindow(
            windowStartPTS: winStart,
            windowEndPTS: winEnd,
            keyframePTS: nil,
            engine: engine,
            maxFrames: ringBuffer.maxFrames
        )
        guard self.engine === engine, self.ringBuffer === ringBuffer, playbackState != .playing else {
            throw CancellationError()
        }
        ringBuffer.replaceWindow(
            decoded.entries,
            anchorPTS: anchorRawPTS,
            coversStartOfStream: decoded.coversStartOfStream,
            coversEndOfStream: decoded.coversEndOfStream
        )
        return anchorRawPTS
    }

    // Stage a verified picture without changing the displayed playhead.
    func referenceEntry(_ packet: VideoPacketEntry, index: VideoPacketIndex,
                        token: ComparisonSyncToken) async throws -> GOPRingBuffer.Entry {
        guard let engine, let ringBuffer, atomicToken == token else { throw CancellationError() }
        if let entry = ringBuffer.entry(matchingRawPTS: packet.pts, tolerance: 0) { return entry }
        try await refillRingBufferIndexed(targetIndex: packet.frameIndex, packetIndex: index,
                                          engine: engine, ringBuffer: ringBuffer, token: token)
        guard let entry = ringBuffer.entry(matchingRawPTS: packet.pts, tolerance: 0) else {
            throw ComparisonFailure.missingFrame
        }
        return entry
    }

    private func refillRingBufferIndexed(
        targetIndex: Int,
        packetIndex: VideoPacketIndex,
        engine: PlaybackEngine,
        ringBuffer: GOPRingBuffer,
        token: ComparisonSyncToken? = nil
    ) async throws {
        let windowSpan = min(packetIndex.count, ringBuffer.maxFrames)
        let half = (windowSpan - 1) / 2
        var startIdx = max(0, targetIndex - half)
        let endIdx = min(packetIndex.count - 1, startIdx + windowSpan - 1)
        startIdx = max(0, endIdx - windowSpan + 1)

        let windowStartPTS = packetIndex.entries[startIdx].pts
        let windowEndPTS = packetIndex.entries[endIdx].pts
        let keyPTS = packetIndex.nearestKeyframe(toPTS: windowStartPTS, direction: .backward)?.pts ?? packetIndex.startTimePTS

        let decoded = try await decodeWindow(
            windowStartPTS: windowStartPTS,
            windowEndPTS: windowEndPTS,
            keyframePTS: keyPTS,
            engine: engine,
            maxFrames: ringBuffer.maxFrames
        )
        guard self.engine === engine, self.ringBuffer === ringBuffer, playbackState != .playing else {
            throw CancellationError()
        }
        if let token, atomicToken != token { throw CancellationError() }
        ringBuffer.replaceWindow(
            decoded.entries,
            anchorPTS: packetIndex.entries[targetIndex].pts,
            coversStartOfStream: startIdx == 0,
            coversEndOfStream: endIdx == packetIndex.count - 1
        )
    }

    private func decodeWindow(
        windowStartPTS: Int64,
        windowEndPTS: Int64,
        keyframePTS: Int64?,
        engine: PlaybackEngine,
        maxFrames: Int
    ) async throws -> GOPWindowDecoder.Result {
        guard let info = mediaInfo,
              let videoStreamIndex = info.videoStreamIndex,
              let format = await engine.videoFormat,
              let parameters = await engine.videoParameters else {
            throw EngineError.noPlayableStream
        }
        let demuxer = await engine.videoDemuxer
        let resolvedKeyPTS: Int64
        if let keyframePTS {
            resolvedKeyPTS = keyframePTS
        } else if streamTimebase.num > 0, streamTimebase.den > 0 {
            let startMedia = MediaTime(value: windowStartPTS, timeBaseNum: streamTimebase.num, timeBaseDen: streamTimebase.den)
            if let entry = await engine.keyframeIndex.entry(atOrBefore: startMedia) {
                resolvedKeyPTS = entry.pts.value(timeBaseNum: streamTimebase.num, timeBaseDen: streamTimebase.den)
            } else {
                resolvedKeyPTS = streamStartPTS
            }
        } else {
            resolvedKeyPTS = streamStartPTS
        }
        let request = GOPWindowDecoder.Request(
            source: activeSource ?? .file(info.url),
            dvdCSSLibraryPath: configuration.dvdCSSLibraryPath,
            videoStreamIndex: videoStreamIndex,
            demuxer: demuxer,
            format: format,
            parameters: parameters,
            decoderPolicy: configuration.decoderPolicy == .hardwarePlayRawPause ? .automatic : configuration.decoderPolicy,
            deinterlaceEnabled: deinterlaceMode == .automatic,
            includeFrameDetails: configuration.isEnabled(.frameTelemetry) || configuration.decoderPolicy == .forceSoftwareRaw,
            timebase: streamTimebase,
            startTimePTS: streamStartPTS,
            streamColor: streamColor,
            streamChroma: streamChroma,
            streamFieldOrder: sourceFieldOrder,
            keyframePTS: resolvedKeyPTS,
            windowStartPTS: windowStartPTS,
            windowEndPTS: windowEndPTS,
            maxFrames: maxFrames
        )
        return try await GOPWindowDecoder.decodeWindow(request)
    }
}
