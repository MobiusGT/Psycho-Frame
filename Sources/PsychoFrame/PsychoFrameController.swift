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
    public internal(set) var mediaInfo: MediaInfo?
    public internal(set) var playbackState: PlaybackState = .idle
    public internal(set) var tracks: TrackState?
    public private(set) var rate: Double = 1
    public private(set) var packetIndex: VideoPacketIndex?
    public internal(set) var videoContentRect: CGRect = .zero {
        didSet {
            if oldValue != videoContentRect { viewportHost?.alignLayers() }
        }
    }
    public private(set) var sourceFieldOrder: FieldOrder = .progressive
    public private(set) var deinterlaceMode: DeinterlaceMode
    public internal(set) var activeLiveASSSlot: LiveASSSlot = .primary
    public internal(set) var renderedSubtitleRects: [RenderedSubtitleRect] = []
    public internal(set) var embeddedSubtitlesVisible: Bool = true
    public internal(set) var liveASSOverrideVisible: Bool = true
    public internal(set) var selectedSubtitleTrackID: StreamID?

    public var viewportDisplayPolicy: ViewportDisplayPolicy {
        didSet {
            guard viewportDisplayPolicy != oldValue else { return }
            recomputeVideoContentRect()
            applyLayerDisplayPolicy()
            scheduleDisplayOverridesSync(reapplyPausedFrame: true)
            scheduleSubtitleRefresh()
        }
    }

    public var viewportTransform: ViewportTransform = .identity {
        didSet {
            guard viewportTransform != oldValue else { return }
            recomputeVideoContentRect()
            scheduleSubtitleRefresh()
        }
    }

    /// Per-session VUI color override. Resets on `open(_:)` and `close()`.
    public var colorOverride: ColorOverride? {
        didSet {
            guard colorOverride != oldValue else { return }
            observation?.setColorOverride(colorOverride)
            scheduleDisplayOverridesSync(reapplyPausedFrame: true)
            scheduleSubtitleRefresh()
        }
    }

    @ObservationIgnored private(set) var engine: PlaybackEngine?
    @ObservationIgnored var activeSource: MediaSource?
    @ObservationIgnored var observation: PlaybackTelemetry?
    @ObservationIgnored private var handler: PlaybackTelemetry.Handler?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored var opening: Task<OpenPayload, Error>?
    @ObservationIgnored weak var displayLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored weak var viewportHost: ViewportHostView?
    @ObservationIgnored weak var sessionDisplayLayer: AVSampleBufferDisplayLayer?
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

    @ObservationIgnored var activeRange: RangeSession?
    @ObservationIgnored var followers: [FollowerLink] = []
    @ObservationIgnored var syncTask: Task<Void, Never>?
    @ObservationIgnored var syncRevision: UInt64 = 0
    @ObservationIgnored var subtitleCompositor: (any SubtitleFrameCompositor)?
    @ObservationIgnored var subtitleEngine: PsychoFrameSubtitleEngine?
    @ObservationIgnored var subtitleEngineCreationTask: Task<PsychoFrameSubtitleEngine, Error>?
    @ObservationIgnored var subtitleLayerHost: SubtitleOverlayHost?
    @ObservationIgnored var subtitleRefreshTask: Task<Void, Never>?
    @ObservationIgnored var subtitlePlaybackTask: Task<Void, Never>?
    @ObservationIgnored var subtitlePlaybackLoopID: UInt64 = 0
    @ObservationIgnored var subtitleSelectionRevision: UInt64 = 0
    @ObservationIgnored var subtitleRevision: UInt64 = 0
    @ObservationIgnored var subtitleRenderGeneration: UInt64 = 0
    @ObservationIgnored var subtitleCompletedGeneration: UInt64 = 0
    @ObservationIgnored var loadedEmbeddedFontSource: MediaSource?
    @ObservationIgnored var lastSubtitleOverlay: RenderedSubtitleOutput?
    @ObservationIgnored var peakTask: Task<Void, Never>?
    @ObservationIgnored var burstHandler: (@MainActor @Sendable (FrameStepAudioBurst) -> Void)?
    @ObservationIgnored var burstPlayer: BurstPlayer?
    @ObservationIgnored var audioRevision: UInt64 = 0
    public internal(set) var externalAudioSource: ExternalAudioSource?
    public internal(set) var audioPeaks: AudioWaveformPeaks?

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
        cancelActiveRange()
        syncTask?.cancel()
        peakTask?.cancel()
        burstPlayer?.stop()
        events?.cancel()
        displayOverrideSyncTask?.cancel()
        subtitleEngineCreationTask?.cancel()
        subtitleRefreshTask?.cancel()
        subtitlePlaybackTask?.cancel()
        subtitleLayerHost?.detach()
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
        if viewportHost == nil, viewportContainerSize == .zero, displayLayer.bounds.width > 0, displayLayer.bounds.height > 0 {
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

    /// Convenience alias for `open(_:)`.
    @discardableResult
    public func load(_ source: MediaSource) async throws -> MediaInfo {
        try await open(source)
    }

    /// Convenience helper opening a 1-based DVD `VIDEO_TS` title (requires `.videoTSCatalog` / `.videoTSDVD`).
    @discardableResult
    public func openVideoTSTitle(_ folderURL: URL, titleIndex: Int, angle: Int = 1) async throws -> MediaInfo {
        try await open(.dvdTitle(folderURL: folderURL, titleIndex: titleIndex, angle: angle))
    }

    @discardableResult
    public func open(_ source: MediaSource) async throws -> MediaInfo {
        if source.isDVDTitle {
            guard PsychoFrame.buildFlavor == .gpl else {
                throw PsychoFrameError.dvdUnsupportedInBuildFlavor
            }
            try requireCapability(.videoTSDVD)
        }
        _ = try source.url
        try Task.checkCancellation()
        resetTimeline()
        resetSubtitlesBeforeOpen()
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
        activeSource = nil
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
        // Supply the engine's single windowless target ourselves so a late viewport
        // can adopt the very same renderer, including queued and paused samples.
        let targetLayer = displayLayer ?? AVSampleBufferDisplayLayer()
        sessionDisplayLayer = targetLayer
        let task = Task { [rate, configuration] () throws -> OpenPayload in
            _ = await pending?.result
            await previous?.close()
            try Task.checkCancellation()
            let target = try source.resolveOpenTarget(dvdCSSLibraryPath: configuration.dvdCSSLibraryPath)
            try Task.checkCancellation()
            await player.attach(displayLayer: targetLayer)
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
            let info = try await player.open(target.url, inputFormat: target.inputFormat)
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
            activeSource = source
            let base = info.videoStream?.timeBase ?? Rational(1, 1_000)
            let resolvedStartPTS = start ?? payload.packetIndex?.startTimePTS ?? 0
            streamTimebase = base
            streamStartPTS = resolvedStartPTS
            if let videoFormat, let videoParams {
                streamChroma = videoParams.pointer.pointee.chroma_location
                streamColor = ColorMetadata(videoFormat.color, chroma: streamChroma, depth: videoFormat.bitDepth, dolbyVision: info.dolbyVision)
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
            applyEngineTrackState(selections)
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
            guard engine === player else { throw CancellationError() }
            listen(to: player)
            refreshPeaks()
            await prepareSubtitlesAfterOpen(for: player)
            guard engine === player else { throw CancellationError() }
            try Task.checkCancellation()
            await syncFollowers(force: true)
            guard engine === player else { throw CancellationError() }
            return info
        } catch {
            if engine === player {
                resetTimeline()
                _ = resetSubtitlesSynchronously()
                opening = nil
                events?.cancel()
                events = nil
                displayOverrideSyncTask?.cancel()
                displayOverrideSyncTask = nil
                engine = nil
                sessionDisplayLayer = nil
                activeSource = nil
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
                playbackState = error is CancellationError ? .idle : .failed
                await player.close()
            }
            throw error
        }
    }

    public func play() async {
        guard let engine, opening == nil else { return }
        burstPlayer?.stop()
        // Evict all GOP ring-buffer frames on Pause -> Play so normal playback carries zero extra footprint.
        ringBuffer?.evictAll()
        activeFrameRawPTS = nil
        await engine.play()
        await updateState(from: engine)
        updateSubtitlePlaybackLoop()
        await syncFollowers()
    }

    public func pause() async {
        cancelActiveRange()
        await pauseTransport()
    }

    func pauseTransport() async {
        guard let engine, opening == nil else { return }
        await engine.pause()
        await updateState(from: engine)
        guard self.engine === engine else { return }
        stopSubtitlePlaybackLoop()
        await syncFollowers(force: true)
        if let shown = await engine.currentShownFrame(), self.engine === engine {
            activeFrameRawPTS = rawPTS(for: shown)
            if let ringBuffer, let entry = makeRingEntry(from: shown) {
                ringBuffer.seedSingle(entry, atStartOfStream: entry.pts.rawPTS <= streamStartPTS)
            }
        }
        if subtitleEngine != nil {
            await refreshActiveSubtitles()
        }
    }

    /// Seek on the normalized timeline. Reel's seek planner works in whole microseconds.
    public func seek(_ time: CMTime) async throws {
        cancelActiveRange()
        try await seekTransport(time)
    }

    func seekTransport(_ time: CMTime) async throws {
        burstPlayer?.stop()
        guard let engine, opening == nil else { throw EngineError.notOpen }
        guard time.isNumeric, let target = MediaTime(CMTimeAdd(clock.origin, time)) else {
            throw EngineError.openFailed("Invalid seek time")
        }
        try Task.checkCancellation()
        guard let report = await engine.seekAndWait(.exact(target)) else { throw EngineError.decoderFailed("Seek timed out") }
        guard !report.cancelled, self.engine === engine else { throw CancellationError() }
        await updateState(from: engine)
        let landed = await engine.lastLandedFrame()
        guard await engine.currentGeneration == report.generation, self.engine === engine else { throw CancellationError() }
        if let landed, playbackState != .playing {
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
        if subtitleEngine != nil {
            await refreshActiveSubtitles()
            updateSubtitlePlaybackLoop()
        }
        await syncFollowers(force: true)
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
        await syncFollowers()
    }

    public func close() async {
        resetTimeline()
        let subEngineToReset = resetSubtitlesSynchronously()
        let subRevision = subtitleRevision
        let linked = followers
        followers.removeAll()
        let player = engine
        let pending = opening
        pending?.cancel()
        opening = nil
        events?.cancel()
        events = nil
        displayOverrideSyncTask?.cancel()
        displayOverrideSyncTask = nil
        engine = nil
        sessionDisplayLayer = nil
        activeSource = nil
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
        if let subEngineToReset {
            try? await subEngineToReset.setEmbeddedTrack(nil)
            if subtitleRevision == subRevision {
                try? await subEngineToReset.setEmbeddedFonts([])
            }
        }
        _ = await pending?.result
        await player?.close()
        for link in linked { await link.controller?.pause() }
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
                case .stateChanged:
                    await self.updateState(from: player)
                    self.updateSubtitlePlaybackLoop()
                    if self.playbackState == .playing, self.syncTask == nil, !self.followers.isEmpty {
                        await self.syncFollowers()
                    }
                case .tracksChanged:
                    let selection = await player.trackState
                    if self.engine === player { self.applyEngineTrackState(selection) }
                case .ended:
                    if await player.playbackState == .ended, self.engine === player {
                        self.playbackState = .ended
                        self.stopSubtitlePlaybackLoop()
                        if let session = self.activeRange {
                            await self.rangeEnded(session)
                        } else {
                            await self.syncFollowers()
                        }
                    }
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
        settings.timePitchAlgorithm = audioTimePitchPolicy.algorithm
        settings.rawVideo = decoderPolicy == .forceSoftwareRaw
        settings.integratesWithSystemMediaControls = integratesWithSystemMediaControls
        settings.allowsPictureInPicture = allowsPictureInPicture
        settings.deinterlaceEnabled = deinterlaceMode == .automatic
        settings.ringBufferMaxFrames = ringBufferEnabled ? gopRingBufferMaxFrames : 0
        return settings
    }
}
