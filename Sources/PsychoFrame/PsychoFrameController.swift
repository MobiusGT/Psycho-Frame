import AVFoundation
import CoreGraphics
import CReelDeps
import Observation
import ReelCore
import ReelEngine

@Observable
@MainActor
public final class PsychoFrameController {
    public let configuration: PsychoFrameConfiguration
    public let clock = PlaybackClock()
    public private(set) var mediaInfo: MediaInfo?
    public internal(set) var playbackState: PlaybackState = .idle
    public private(set) var tracks: TrackState?
    public private(set) var rate: Double = 1
    public private(set) var packetIndex: VideoPacketIndex?
    public internal(set) var videoContentRect: CGRect = .zero
    public private(set) var sourceFieldOrder: FieldOrder = .progressive
    public private(set) var deinterlaceMode: DeinterlaceMode

    public var viewportDisplayPolicy: ViewportDisplayPolicy {
        didSet {
            guard viewportDisplayPolicy != oldValue else { return }
            recomputeVideoContentRect()
            applyLayerDisplayPolicy()
            scheduleDisplayOverridesSync(reapplyPausedFrame: true)
        }
    }

    public var viewportTransform: ViewportTransform = .identity {
        didSet {
            guard viewportTransform != oldValue else { return }
            recomputeVideoContentRect()
        }
    }

    /// Per-session VUI color override. Resets on `open(_:)` and `close()`.
    public var colorOverride: ColorOverride? {
        didSet {
            guard colorOverride != oldValue else { return }
            observation?.setColorOverride(colorOverride)
            scheduleDisplayOverridesSync(reapplyPausedFrame: true)
        }
    }

    @ObservationIgnored private(set) var engine: PlaybackEngine?
    @ObservationIgnored var observation: PlaybackTelemetry?
    @ObservationIgnored private var handler: PlaybackTelemetry.Handler?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored var opening: Task<OpenPayload, Error>?
    @ObservationIgnored weak var displayLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored var ringBuffer: GOPRingBuffer?
    @ObservationIgnored var activeFrameRawPTS: Int64?
    @ObservationIgnored var sourcePixelCrop: PixelCrop = .zero
    @ObservationIgnored var viewportContainerSize: CGSize = .zero
    @ObservationIgnored var displayOverrideSyncTask: Task<Void, Never>?
    @ObservationIgnored var lastSyncedDisplayOverrides: VideoOutput.DisplayOverrides?
    @ObservationIgnored var streamTimebase: Rational = Rational(1, 1_000)
    @ObservationIgnored var streamStartPTS: Int64 = 0
    @ObservationIgnored var streamColor: ColorMetadata = ColorMetadata()
    @ObservationIgnored var streamChroma: AVChromaLocation = AVCHROMA_LOC_UNSPECIFIED

    struct OpenPayload: Sendable {
        let info: MediaInfo
        let packetIndex: VideoPacketIndex?
    }

    public init(configuration: PsychoFrameConfiguration = .default) {
        self.configuration = configuration
        self.viewportDisplayPolicy = configuration.viewportDisplayPolicy
        self.deinterlaceMode = configuration.deinterlaceMode
    }

    isolated deinit {
        events?.cancel()
        displayOverrideSyncTask?.cancel()
        ringBuffer?.evictAll()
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
        if viewportContainerSize == .zero, displayLayer.bounds.width > 0, displayLayer.bounds.height > 0 {
            viewportContainerSize = displayLayer.bounds.size
        }
        applyLayerDisplayPolicy()
        recomputeVideoContentRect()
    }

    public var latestFrameMetadata: FrameMetadata? { observation?.latest }
    public var activePipelineInfo: ActivePipelineInfo? { observation?.pipeline }
    public var diagnostics: PlaybackDiagnostics? { observation?.diagnostics }
    public var gopRingBufferStats: GOPRingBufferStats? { ringBuffer?.stats }

    /// True when the probed stream or latest decoded frame reports interlaced fields.
    public var isSourceInterlaced: Bool {
        sourceFieldOrder != .progressive || latestFrameMetadata?.isSourceInterlaced == true
    }

    /// Current presentation-order frame index when `.packetIndex` capability is enabled, else `nil`.
    public var currentFrameIndex: Int? {
        guard let packetIndex, engine != nil, opening == nil else { return nil }
        if let rawPTS = activeFrameRawPTS {
            return packetIndex.nearestFrame(toPTS: rawPTS)?.frameIndex
        }
        guard let ticks = packetIndex.ticks(forRawCMTime: clock.rawTime) else { return nil }
        return packetIndex.nearestFrame(toPTS: ticks)?.frameIndex
    }

    /// Snaps a normalized timeline timestamp in milliseconds to the nearest indexed video frame.
    /// Returns `nil` when `.packetIndex` capability is disabled or no file is open.
    public func snapToNearestFrame(ms: Double) -> VideoPacketEntry? {
        guard let packetIndex, engine != nil, opening == nil else { return nil }
        return packetIndex.snapToNearestFrame(ms: ms)
    }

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
        displayOverrideSyncTask?.cancel()
        displayOverrideSyncTask = nil
        observation?.setHandler(nil)
        pending?.cancel()
        ringBuffer?.evictAll()
        ringBuffer = nil

        let player = PlaybackEngine(configuration: configuration.engineSettings)
        let sync = player.synchronizer
        let telemetry = PlaybackTelemetry(configuration, clock: { sync.currentTime() })
        telemetry?.setHandler(handler)
        observation = telemetry
        engine = player
        clock.bind(nil)
        mediaInfo = nil
        tracks = nil
        packetIndex = nil
        colorOverride = nil
        sourceFieldOrder = .progressive
        sourcePixelCrop = .zero
        deinterlaceMode = configuration.deinterlaceMode
        activeFrameRawPTS = nil
        lastSyncedDisplayOverrides = nil
        videoContentRect = .zero
        playbackState = .opening

        let wantsPacketIndex = configuration.isEnabled(.packetIndex)
        let task = Task { [displayLayer, rate, configuration] () throws -> OpenPayload in
            _ = await pending?.result
            await previous?.close()
            try Task.checkCancellation()
            if let displayLayer { await player.attach(displayLayer: displayLayer) }
            if let telemetry { await player.setVideoObservation(telemetry) }
            await player.setMuted(configuration.slowMotionAudioPolicy.mutes(at: rate))
            await player.setRate(rate)
            async let indexedTask: VideoPacketIndex? = {
                guard wantsPacketIndex else { return nil }
                do {
                    return try await PsychoFrameTools.indexVideoPackets(source)
                } catch EngineError.noPlayableStream {
                    return nil
                }
            }()
            let info = try await player.open(url)
            let indexed = try await indexedTask
            try Task.checkCancellation()
            if info.videoStreamIndex != nil, await player.lastLandedFrame() == nil {
                throw EngineError.decoderFailed("No video frame landed during open")
            }
            return OpenPayload(info: info, packetIndex: info.videoStreamIndex != nil ? indexed : nil)
        }
        opening = task
        do {
            let payload = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            let info = payload.info
            let start = await player.videoStartPTS
            let selections = await player.trackState
            let state = await player.playbackState
            let fieldOrder = await player.videoFieldOrder
            let cropInsets = await player.videoPixelCropInsets
            let videoFormat = await player.videoFormat
            let videoParams = await player.videoParameters
            let landed = await player.lastLandedFrame()
            try Task.checkCancellation()
            guard engine === player else { throw CancellationError() }
            opening = nil
            let base = info.videoStream?.timeBase ?? Rational(1, 1_000)
            let resolvedStartPTS = start ?? payload.packetIndex?.startTimePTS ?? 0
            streamTimebase = base
            streamStartPTS = resolvedStartPTS
            if let videoFormat, let videoParams {
                streamChroma = videoParams.pointer.pointee.chroma_location
                streamColor = ColorMetadata(videoFormat.color, chroma: streamChroma, depth: videoFormat.bitDepth)
            } else {
                streamChroma = AVCHROMA_LOC_UNSPECIFIED
                streamColor = ColorMetadata()
            }

            var origin = CMTime.zero
            if let start, let videoBase = info.videoStream?.timeBase {
                origin = RationalTime(rawPTS: start, timebase: videoBase).rawCMTime
            } else if let start = info.startTime {
                origin = CMTime(value: start.microseconds, timescale: 1_000_000)
            }
            clock.bind(player, origin: origin)
            mediaInfo = info
            tracks = selections
            packetIndex = payload.packetIndex
            sourceFieldOrder = fieldOrder
            sourcePixelCrop = PixelCrop(
                top: cropInsets.top,
                bottom: cropInsets.bottom,
                left: cropInsets.left,
                right: cropInsets.right
            )
            if configuration.ringBufferEnabled {
                let buffer = GOPRingBuffer(
                    maxFrames: configuration.gopRingBufferMaxFrames,
                    maxBytes: configuration.gopRingBufferMaxBytes
                )
                ringBuffer = buffer
                if let landed, let entry = makeRingEntry(from: landed) {
                    buffer.seedSingle(entry, atStartOfStream: true)
                    activeFrameRawPTS = entry.pts.rawPTS
                }
            } else if let landed {
                activeFrameRawPTS = rawPTS(for: landed)
            }
            playbackState = state
            recomputeVideoContentRect()
            applyLayerDisplayPolicy()
            await syncDisplayOverrides(reapplyPausedFrame: true)
            listen(to: player)
            return info
        } catch {
            if engine === player {
                opening = nil
                engine = nil
                observation = nil
                ringBuffer?.evictAll()
                ringBuffer = nil
                packetIndex = nil
                colorOverride = nil
                sourceFieldOrder = .progressive
                sourcePixelCrop = .zero
                activeFrameRawPTS = nil
                videoContentRect = .zero
                playbackState = error is CancellationError ? .idle : .failed
                await player.close()
            }
            throw error
        }
    }

    public func play() async {
        guard let engine, opening == nil else { return }
        // Evict all GOP ring-buffer frames on Pause -> Play so normal playback carries zero extra footprint.
        ringBuffer?.evictAll()
        activeFrameRawPTS = nil
        await engine.play()
        await updateState(from: engine)
    }

    public func pause() async {
        guard let engine, opening == nil else { return }
        await engine.pause()
        await updateState(from: engine)
        if let shown = await engine.currentShownFrame() {
            activeFrameRawPTS = rawPTS(for: shown)
            if let ringBuffer, let entry = makeRingEntry(from: shown) {
                ringBuffer.seedSingle(entry, atStartOfStream: entry.pts.rawPTS <= streamStartPTS)
            }
        }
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
        if let landed = await engine.lastLandedFrame() {
            let landedRaw = rawPTS(for: landed)
            activeFrameRawPTS = landedRaw
            if let ringBuffer {
                if let entry = makeRingEntry(from: landed) {
                    ringBuffer.seedSingle(entry, atStartOfStream: entry.pts.rawPTS <= streamStartPTS)
                } else {
                    ringBuffer.evictAll()
                }
            }
        } else {
            ringBuffer?.evictAll()
            activeFrameRawPTS = nil
        }
    }

    /// Toggles deinterlacing at runtime (flushes ring buffer and refreshes paused frame when open).
    public func setDeinterlaceMode(_ mode: DeinterlaceMode) async {
        guard mode != deinterlaceMode else { return }
        deinterlaceMode = mode
        guard let engine else { return }
        await engine.setDeinterlaceEnabled(mode == .automatic)
        ringBuffer?.evictAll()
        guard opening == nil, playbackState == .paused || playbackState == .ready else { return }
        let current = clock.currentTime
        if current.isNumeric {
            try? await seek(current)
        }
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
        displayOverrideSyncTask?.cancel()
        displayOverrideSyncTask = nil
        engine = nil
        observation?.setHandler(nil)
        observation = nil
        ringBuffer?.evictAll()
        ringBuffer = nil
        packetIndex = nil
        colorOverride = nil
        sourceFieldOrder = .progressive
        sourcePixelCrop = .zero
        activeFrameRawPTS = nil
        lastSyncedDisplayOverrides = nil
        videoContentRect = .zero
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
        settings.integratesWithSystemMediaControls = integratesWithSystemMediaControls
        settings.allowsPictureInPicture = allowsPictureInPicture
        settings.deinterlaceEnabled = deinterlaceMode == .automatic
        settings.ringBufferMaxFrames = ringBufferEnabled ? gopRingBufferMaxFrames : 0
        return settings
    }
}
