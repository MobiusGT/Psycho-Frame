import AVFoundation
import Observation
import ReelCore
import ReelEngine

@Observable
@MainActor
public final class PsychoFrameController {
    public let configuration: PsychoFrameConfiguration
    public let clock = PlaybackClock()
    public private(set) var mediaInfo: MediaInfo?
    public private(set) var playbackState: PlaybackState = .idle
    public private(set) var tracks: TrackState?
    public private(set) var rate: Double = 1

    @ObservationIgnored private(set) var engine: PlaybackEngine?
    @ObservationIgnored private var observation: PlaybackTelemetry?
    @ObservationIgnored private var handler: PlaybackTelemetry.Handler?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var opening: Task<MediaInfo, Error>?
    @ObservationIgnored private weak var displayLayer: AVSampleBufferDisplayLayer?

    public init(configuration: PsychoFrameConfiguration = .default) {
        self.configuration = configuration
    }

    isolated deinit {
        events?.cancel()
        if let engine {
            let pending = opening
            pending?.cancel()
            Task {
                _ = await pending?.result
                await engine.close()
            }
        }
    }

    /// Attach before open. Without a layer, Reel renders to its windowless target.
    public func attach(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
    }

    public var latestFrameMetadata: FrameMetadata? { observation?.latest }
    public var activePipelineInfo: ActivePipelineInfo? { observation?.pipeline }

    /// Runs synchronously on the presenter for each accepted sample. Keep the handler brief.
    public func setFrameMetadataHandler(_ handler: (@Sendable (FrameMetadata) -> Void)?) {
        guard configuration.isEnabled(.frameTelemetry) else { return }
        self.handler = handler
        observation?.setHandler(handler)
    }

    @discardableResult
    public func open(_ source: MediaSource) async throws -> MediaInfo {
        let url = try source.url
        try Task.checkCancellation()
        let previous = engine
        let pending = opening
        events?.cancel()
        observation?.setHandler(nil)
        pending?.cancel()
        let player = PlaybackEngine(configuration: configuration.engineSettings)
        let telemetry = PlaybackTelemetry(configuration)
        telemetry?.setHandler(handler)
        observation = telemetry
        engine = player
        clock.bind(nil)
        mediaInfo = nil
        tracks = nil
        playbackState = .opening
        let task = Task { [displayLayer, rate, configuration] in
            _ = await pending?.result
            await previous?.close()
            try Task.checkCancellation()
            if let displayLayer { await player.attach(displayLayer: displayLayer) }
            if let telemetry { await player.setVideoObservation(telemetry) }
            await player.setMuted(configuration.slowMotionAudioPolicy.mutes(at: rate))
            await player.setRate(rate)
            let info = try await player.open(url)
            try Task.checkCancellation()
            if info.videoStreamIndex != nil, await player.lastLandedFrame() == nil {
                throw EngineError.decoderFailed("No video frame landed during open")
            }
            return info
        }
        opening = task
        do {
            let info = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            let start = await player.videoStartPTS
            let selections = await player.trackState
            let state = await player.playbackState
            try Task.checkCancellation()
            guard engine === player else { throw CancellationError() }
            opening = nil
            var origin = CMTime.zero
            if let start, let base = info.videoStream?.timeBase {
                origin = RationalTime(rawPTS: start, timebase: base).rawCMTime
            } else if let start = info.startTime {
                origin = CMTime(value: start.microseconds, timescale: 1_000_000)
            }
            clock.bind(player, origin: origin)
            mediaInfo = info
            tracks = selections
            playbackState = state
            listen(to: player)
            return info
        } catch {
            if engine === player {
                opening = nil
                engine = nil
                observation = nil
                playbackState = error is CancellationError ? .idle : .failed
                await player.close()
            }
            throw error
        }
    }

    public func play() async {
        guard let engine, opening == nil else { return }
        await engine.play()
        await updateState(from: engine)
    }

    public func pause() async {
        guard let engine, opening == nil else { return }
        await engine.pause()
        await updateState(from: engine)
    }

    /// Seek on the normalized timeline. Reel's seek planner works in whole microseconds.
    public func seek(_ time: CMTime) async throws {
        guard let engine, opening == nil else { throw EngineError.notOpen }
        guard time.isNumeric, let target = MediaTime(CMTimeAdd(clock.origin, time)) else {
            throw EngineError.openFailed("Invalid seek time")
        }
        try Task.checkCancellation()
        guard let report = await engine.seekAndWait(.exact(target)) else { throw EngineError.decoderFailed("Seek timed out") }
        guard !report.cancelled, self.engine === engine else { throw CancellationError() }
        await updateState(from: engine)
    }

    /// Speeds outside the supported interval are clamped. A non-finite input resets to normal.
    public func setRate(_ value: Double) async {
        let speed = value.isFinite ? min(2, max(0.25, value)) : 1
        rate = speed
        guard let engine else { return }
        await engine.setMuted(configuration.slowMotionAudioPolicy.mutes(at: speed))
        guard self.engine === engine, rate == speed else { return }
        await engine.setRate(speed)
    }

    public func close() async {
        let player = engine
        let pending = opening
        pending?.cancel()
        opening = nil
        events?.cancel()
        events = nil
        engine = nil
        observation?.setHandler(nil)
        observation = nil
        clock.bind(nil)
        mediaInfo = nil
        tracks = nil
        playbackState = .idle
        _ = await pending?.result
        await player?.close()
    }

    private func updateState(from player: PlaybackEngine) async {
        let state = await player.playbackState
        if engine === player { playbackState = state }
    }

    private func listen(to player: PlaybackEngine) {
        events = Task { [weak self] in
            for await event in player.events {
                guard let self, self.engine === player, !Task.isCancelled else { return }
                switch event {
                case .stateChanged: await self.updateState(from: player)
                case .tracksChanged(let tracks): self.tracks = tracks
                case .decoderChanged(let kind, _): self.mediaInfo?.videoDecoder = kind
                default: break
                }
            }
        }
    }
}

extension PsychoFrameConfiguration {
    var engineSettings: PlaybackEngine.Configuration {
        var settings = PlaybackEngine.Configuration(
            audioMode: audioOutputEnabled ? .playback : .headless,
            environment: ReelEnvironment(["REEL_IINA_WATCH_LATER": ""]),
            hardwareDecoding: decoderPolicy == .automatic,
            keyframePreview: false, preventsDisplaySleep: false, generatesThumbnails: false,
            discoversExternalSubtitles: false, prefetchesSubtitles: false, hybridDecoding: false
        )
        settings.embedded = true
        settings.rawVideo = decoderPolicy == .forceSoftwareRaw
        return settings
    }
}
