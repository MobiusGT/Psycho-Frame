import AVFoundation
import ReelCore
import ReelEngine

/// Absolute container stream index.
public typealias StreamID = Int

/// A separate audio file played in sync with the video (requires ``PsychoFrameCapability/externalAudioSync``).
public struct ExternalAudioSource: Sendable, Hashable {
    /// Local file URL of the audio source.
    public let url: URL
    /// Absolute container stream index. Nil selects the default audio stream.
    public let trackIndex: Int?
    /// Positive offsets delay the first audio sample relative to normalized video zero.
    public let offsetPTS: RationalTime

    /// Creates an external source. A positive `offsetPTS` delays the audio against the video.
    public init(url: URL, trackIndex: Int? = nil, offsetPTS: RationalTime = .init(rawPTS: 0, timebase: Rational(1, 1))) {
        self.url = url
        self.trackIndex = trackIndex
        self.offsetPTS = offsetPTS
    }
}

extension AudioTimePitchPolicy {
    var algorithm: AVAudioTimePitchAlgorithm {
        switch self {
        case .timeDomain: .timeDomain
        case .spectral: .spectral
        case .varispeed: .varispeed
        }
    }
}

extension PsychoFrameController {
    /// Nil disables audio. Selecting an embedded track also detaches external audio.
    public func selectAudioTrack(_ trackID: StreamID?) async throws {
        guard let engine, opening == nil else { throw EngineError.notOpen }
        if let trackID, tracks?.audio.contains(where: { $0.streamIndex == trackID }) != true {
            throw TimelineError.invalidTrack
        }
        audioRevision &+= 1
        let revision = audioRevision
        try await engine.replaceAudio(track: trackID)
        let selection = await engine.trackState
        guard revision == audioRevision, self.engine === engine else { throw CancellationError() }
        externalAudioSource = nil
        applyEngineTrackState(selection)
        mediaInfo?.audioStreamIndex = trackID
        refreshPeaks()
    }

    /// Plays `source` in place of the embedded audio, or restores the embedded track when `source` is `nil`.
    public func attachExternalAudio(_ source: ExternalAudioSource?) async throws {
        try requireCapability(.externalAudioSync)
        guard let engine, opening == nil else { throw EngineError.notOpen }
        guard let source else {
            try await selectAudioTrack(mediaInfo?.audioStreamIndex)
            return
        }
        guard source.url.isFileURL, source.offsetPTS.cmTime.isNumeric,
              let offset = MediaTime(source.offsetPTS.cmTime), let origin = MediaTime(clock.origin) else {
            throw TimelineError.invalidArgument
        }
        audioRevision &+= 1
        let revision = audioRevision
        let input = try await ExternalAudioInput.open(source.url, track: source.trackIndex)
        try Task.checkCancellation()
        guard revision == audioRevision, self.engine === engine else { throw CancellationError() }
        try await engine.replaceAudio(track: nil, external: input, delay: origin + offset - input.origin)
        let selection = await engine.trackState
        guard revision == audioRevision, self.engine === engine else { throw CancellationError() }
        applyEngineTrackState(selection)
        externalAudioSource = source
        refreshPeaks()
    }

    private var activeAudio: (source: MediaSource, index: Int?)? {
        if let externalAudioSource { return (.file(externalAudioSource.url), externalAudioSource.trackIndex) }
        guard let info = mediaInfo, let index = info.audioStreamIndex else { return nil }
        return (activeSource ?? .file(info.url), index)
    }

    func refreshPeaks() {
        guard configuration.isEnabled(.audioPeakTap) else { return }
        peakTask?.cancel()
        audioPeaks = nil
        guard let audio = activeAudio else { return }
        let count = configuration.audioPeakBucketCount
        let revision = audioRevision
        peakTask = Task(priority: .utility) { [weak self] in
            let peaks = try? await PsychoFrameTools.extractWaveformPeaks(
                from: audio.source, trackIndex: audio.index, bucketCount: count
            )
            if !Task.isCancelled, let self, self.audioRevision == revision { self.audioPeaks = peaks }
        }
    }

    /// Receives a ``FrameStepAudioBurst`` after each frame step. Ignored unless ``PsychoFrameCapability/frameStepAudioBurst`` is enabled.
    public func setFrameStepAudioBurstHandler(_ handler: (@MainActor @Sendable (FrameStepAudioBurst) -> Void)?) {
        guard configuration.isEnabled(.frameStepAudioBurst) else { return }
        burstHandler = handler
    }

    func emitStepBurst() async throws {
        guard let audio = activeAudio, let raw = activeFrameRawPTS, let engine,
              playbackState == .paused, !effectiveEngineMuted,
              configuration.audioOutputEnabled || burstHandler != nil else { return }
        let pts = RationalTime(rawPTS: raw, startPTS: streamStartPTS, timebase: streamTimebase)
        let duration = configuration.frameStepAudioBurstDuration
        let offset = externalAudioSource?.offsetPTS.cmTime
        let revision = audioRevision
        guard let burst = try await PsychoFrameTools.withReader(audio.source, { reader in
            try AudioReader(reader, audio.index).burst(pts: pts, offset: offset, duration: duration)
        }), revision == audioRevision, self.engine === engine, raw == activeFrameRawPTS, playbackState == .paused else { return }
        if configuration.audioOutputEnabled, !effectiveEngineMuted {
            if burstPlayer == nil { burstPlayer = BurstPlayer() }
            burstPlayer?.play(burst, volume: volume)
        }
        burstHandler?(burst)
    }
}
