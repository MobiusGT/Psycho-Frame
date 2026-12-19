import AVFoundation
import CoreGraphics
import CReelDeps
import Observation
import ReelCore
import ReelEngine

/// An embeddable, main-actor player for frame-accurate inspection of one media source at a time.
/// Create one per viewport, configure it once with ``PsychoFrameConfiguration``, then ``open(_:)``
/// media and drive it with ``play()``, ``pause()``, seeks and frame steps. Every instance is isolated:
/// its own clock, renderer, `libass` instance and caches, with nothing written to disk.
@Observable
@MainActor
public final class PsychoFrameController {
    /// The settings this player was created with. Create a new controller to change them.
    public let configuration: PsychoFrameConfiguration
    /// The playback clock. Observe it only in small leaf views, because it ticks during playback.
    public let clock = PlaybackClock()
    /// Stream information for the open media, or `nil` while nothing is open.
    public internal(set) var mediaInfo: MediaInfo?
    /// The transport state (`idle`, `opening`, `ready`, `playing`, `paused`, `seeking`, `ended` or `failed`).
    public internal(set) var playbackState: PlaybackState = .idle
    /// Audio and subtitle track selection for the open media.
    public internal(set) var tracks: TrackState?
    /// Current playback rate, set through ``setRate(_:)`` (0.25 to 2.0).
    public private(set) var rate: Double = 1

    /// Normalized output volume in `0.0...1.0` (default `1.0`). Maps to `PlaybackEngine`'s `0...100`
    /// perceptual volume scale (`1.0` -> linear gain `1.0`).
    public var volume: Float = 1.0 {
        didSet {
            let clamped = Self.clampVolume(volume)
            if volume != clamped {
                volume = clamped
                return
            }
            guard volume != oldValue else { return }
            scheduleAudioControlSync()
        }
    }

    /// Explicit mute toggle for this player instance (independent of `slowMotionAudioPolicy`).
    public var isMuted: Bool = false {
        didSet {
            guard isMuted != oldValue else { return }
            scheduleAudioControlSync()
        }
    }
    /// The demux-only packet index once built (requires ``PsychoFrameCapability/packetIndex``).
    public private(set) var packetIndex: VideoPacketIndex? {
        didSet { metalSession?.state.withLock { $0.index = packetIndex } }
    }
    /// The Blu-ray catalog of the open playlist, when it was opened with one (requires `.bdmvCatalog`).
    public private(set) var bdmvCatalog: BDMVCatalog?
    /// The fitted video rectangle inside the viewport container, in points with a top-left origin.
    /// It includes zoom and pan, so it can extend past the container.
    public internal(set) var videoContentRect: CGRect = .zero {
        didSet {
            if oldValue != videoContentRect { viewportHost?.alignLayers() }
        }
    }
    /// Field order reported by the open video stream.
    public private(set) var sourceFieldOrder: FieldOrder = .progressive
    /// Current deinterlace mode. Change it with ``setDeinterlaceMode(_:)``.
    public private(set) var deinterlaceMode: DeinterlaceMode
    /// The live ASS slot currently shown. Switch with ``setActiveLiveASSSlot(_:)``.
    public internal(set) var activeLiveASSSlot: LiveASSSlot = .primary
    /// Bounds of the subtitles on screen (requires ``PsychoFrameCapability/subtitleBoundingRects``).
    public internal(set) var renderedSubtitleRects: [RenderedSubtitleRect] = []
    /// Whether the selected embedded subtitle track is drawn.
    public internal(set) var embeddedSubtitlesVisible: Bool = true
    /// Whether the active live ASS slot is drawn.
    public internal(set) var liveASSOverrideVisible: Bool = true
    /// Stream index of the selected embedded subtitle track, or `nil` when none is selected.
    public internal(set) var selectedSubtitleTrackID: StreamID?

    /// Crop, aspect and scaling policy for the picture. Applies live and persists across opens.
    public var viewportDisplayPolicy: ViewportDisplayPolicy {
        didSet {
            guard viewportDisplayPolicy != oldValue else { return }
            recomputeVideoContentRect()
            applyLayerDisplayPolicy()
            scheduleDisplayOverridesSync(reapplyPausedFrame: true)
            scheduleSubtitleRefresh()
        }
    }

    /// Zoom and pan applied on top of the fitted picture. Applies live and persists across opens.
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
            metalSession?.state.withLock { $0.override = colorOverride }
            scheduleDisplayOverridesSync(reapplyPausedFrame: true)
            scheduleSubtitleRefresh()
        }
    }

    /// Shows HDR10 (PQ) and HLG video with native EDR headroom when `true`; tone-maps it into SDR
    /// when `false`. Starts from ``PsychoFrameConfiguration/hdrOutputEnabled``, applies live while playing
    /// or paused, and persists across ``open(_:)`` and ``close()``. SDR sources look the same either way.
    /// Only on-screen output changes: captures, the frame tap and exports keep their own color handling.
    public var hdrOutputEnabled: Bool {
        didSet {
            guard hdrOutputEnabled != oldValue else { return }
            applyHDROutputPolicy()
            scheduleDisplayOverridesSync(reapplyPausedFrame: true, refreshingPausedFrame: true)
            scheduleSubtitleRefresh()
        }
    }

    @ObservationIgnored private(set) var engine: PlaybackEngine?
    @ObservationIgnored var activeSource: MediaSource?
    @ObservationIgnored var metalSession: MetalSession?
    @ObservationIgnored var metalTap: MetalFrameTap?
    @ObservationIgnored var metalBudget: ResourceBudgetCoordinator?
    @ObservationIgnored var comparisonHandler: (@Sendable (ReferenceComparisonResult) -> Void)?
    @ObservationIgnored var atomicToken: ComparisonSyncToken?
    @ObservationIgnored var observation: PlaybackTelemetry?
    @ObservationIgnored private var handler: PlaybackTelemetry.Handler?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored var opening: Task<MediaInfo, Error>?
    @ObservationIgnored private var openRevision: UInt64 = 0
    @ObservationIgnored private var dvdStaging: DVDStaging?
    @ObservationIgnored var indexing: Task<Void, Never>?
    @ObservationIgnored private var networkIndex = false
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
    @ObservationIgnored var audioControlSyncTask: Task<Void, Never>?
    @ObservationIgnored var seekRevision: UInt64 = 0
    @ObservationIgnored var coalescedSeekTask: Task<Void, Never>?
    @ObservationIgnored var pendingCoalescedSeek: (time: CMTime, exact: Bool)?
    @ObservationIgnored var pendingSeekTargetSeconds: Double?
    /// The attached external soundtrack, if any.
    public internal(set) var externalAudioSource: ExternalAudioSource?
    /// Waveform peaks for the active audio track (requires ``PsychoFrameCapability/exactPTSAudioPeaks``).
    public internal(set) var audioPeaks: AudioWaveformPeaks?

    /// Creates an idle player. Nothing decodes or runs in the background until you open media.
    public init(configuration: PsychoFrameConfiguration = .default) {
        self.configuration = configuration
        self.viewportDisplayPolicy = configuration.viewportDisplayPolicy
        self.deinterlaceMode = configuration.deinterlaceMode
        self.hdrOutputEnabled = configuration.hdrOutputEnabled
    }

    /// Creates an idle controller sharing admission limits with other inspection sessions.
    public convenience init(configuration: PsychoFrameConfiguration, resourceBudgetCoordinator: ResourceBudgetCoordinator) {
        self.init(configuration: configuration)
        metalBudget = resourceBudgetCoordinator
    }

    isolated deinit {
        metalSession?.advance()
        cancelActiveRange()
        indexing?.cancel()
        syncTask?.cancel()
        peakTask?.cancel()
        burstPlayer?.stop()
        events?.cancel()
        displayOverrideSyncTask?.cancel()
        audioControlSyncTask?.cancel()
        coalescedSeekTask?.cancel()
        subtitleEngineCreationTask?.cancel()
        subtitleRefreshTask?.cancel()
        subtitlePlaybackTask?.cancel()
        subtitleLayerHost?.detach()
        ringBuffer?.evictAll()
        if let engine {
            let pending = opening
            pending?.cancel()
            Task { [dvdStaging] in
                _ = await pending?.result
                await engine.close()
                dvdStaging?.release()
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

    /// Metadata of the most recent presented frame (requires ``PsychoFrameCapability/frameTelemetry``).
    public var latestFrameMetadata: FrameMetadata? { observation?.latest }
    /// Active decoder and color pipeline (requires ``PsychoFrameCapability/pipelineTelemetry``).
    public var activePipelineInfo: ActivePipelineInfo? { observation?.pipeline }
    /// Live drop, decode time, frame rate and A/V sync figures (requires ``PsychoFrameCapability/pipelineTelemetry``).
    public var diagnostics: PlaybackDiagnostics? { observation?.diagnostics }
    /// Occupancy of the decoded frame ring, or `nil` when the ring is off.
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

    /// Reuse the catalog just read for the title picker. Use its rootURL as the DVD source.
    @discardableResult
    public func load(_ source: MediaSource, dvdCatalog: DVDCatalog) async throws -> MediaInfo {
        try await open(source, catalog: dvdCatalog)
    }

    /// Convenience helper opening a 1-based DVD `VIDEO_TS` title (requires `.videoTSCatalog` / `.videoTSDVD`).
    @discardableResult
    public func openVideoTSTitle(_ folderURL: URL, titleIndex: Int, angle: Int = 1) async throws -> MediaInfo {
        try await open(.dvdTitle(folderURL: folderURL, titleIndex: titleIndex, angle: angle))
    }

    /// Reuse the catalog just read for the playlist picker (requires `.bdmvCatalog`).
    @discardableResult
    public func load(_ source: MediaSource, bdmvCatalog: BDMVCatalog) async throws -> MediaInfo {
        try await open(source, catalog: nil, bdmvCatalog: bdmvCatalog)
    }

    /// Catalogs a decrypted Blu-ray folder (disc root, `BDMV` or `.mpls`) and opens one playlist
    /// and angle as a single timeline (requires `.bdmvCatalog`).
    @discardableResult
    public func openBDMVPlaylist(_ folderURL: URL, playlistID: Int, angle: Int = 1) async throws -> MediaInfo {
        try requireCapability(.bdmvCatalog)
        openRevision &+= 1
        let revision = openRevision
        let catalog = try await PsychoFrameTools.catalogBDMV(at: folderURL)
        guard revision == openRevision else { throw CancellationError() }
        return try await open(.bdmvPlaylist(folderURL: catalog.rootURL, playlistID: playlistID, angle: angle), catalog: nil, bdmvCatalog: catalog)
    }

    /// Opens `source`, replacing any open media, and shows its first frame without playing.
    /// Per-session state resets: ``colorOverride``, ``deinterlaceMode``, track selection, external audio
    /// and any A-B range. ``viewportDisplayPolicy``, ``viewportTransform``, ``volume``, ``isMuted`` and
    /// ``hdrOutputEnabled`` carry over. Throws when the source cannot be read or decoded.
    @discardableResult
    public func open(_ source: MediaSource) async throws -> MediaInfo {
        try await open(source, catalog: nil)
    }

    /// Opens a selection from ``DVDFolderResolver/resolve(_:dvdCSSLibraryPath:)``, reusing its DVD or Blu-ray catalog.
    @discardableResult
    public func load(_ selection: ResolvedMediaSelection) async throws -> MediaInfo {
        try await open(selection.source, catalog: selection.catalog, bdmvCatalog: selection.bdmvCatalog, staging: selection.staging)
    }

    private func open(
        _ source: MediaSource, catalog: DVDCatalog?, bdmvCatalog: BDMVCatalog? = nil, staging: DVDStaging? = nil
    ) async throws -> MediaInfo {
        if source.isDVDTitle {
            guard PsychoFrame.buildFlavor == .gpl else {
                throw PsychoFrameError.dvdUnsupportedInBuildFlavor
            }
            try requireCapability(.videoTSDVD)
        }
        if source.isBDMVPlaylist { try requireCapability(.bdmvCatalog) }
        _ = try source.url
        try Task.checkCancellation()
        let metal = configuration.isEnabled(.dualSourceMetalTap)
            ? try MetalSession(configuration: configuration, revision: openRevision &+ 1, tap: metalTap, budget: metalBudget) : nil
        try staging?.acquire()
        metalSession?.advance()
        metalSession = metal
        atomicToken = nil
        openRevision &+= 1
        let previousStaging = dvdStaging
        dvdStaging = staging
        networkIndex = false
        cancelIndexing()
        resetTimeline()
        resetSubtitlesBeforeOpen()
        let previous = engine
        let pending = opening
        events?.cancel()
        displayOverrideSyncTask?.cancel()
        displayOverrideSyncTask = nil
        audioControlSyncTask?.cancel()
        audioControlSyncTask = nil
        cancelCoalescedSeek()
        observation?.setHandler(nil)
        pending?.cancel()
        ringBuffer?.evictAll()
        ringBuffer = nil

        let player = PlaybackEngine(configuration: configuration.engineSettings)
        let sync = player.synchronizer
        let telemetry = PlaybackTelemetry(configuration, metal: metal, clock: { sync.currentTime() })
        telemetry?.setHandler(handler)
        observation = telemetry
        engine = player
        activeSource = nil
        self.bdmvCatalog = nil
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

        // Supply the engine's single windowless target ourselves so a late viewport
        // can adopt the very same renderer, including queued and paused samples.
        let targetLayer = displayLayer ?? AVSampleBufferDisplayLayer()
        sessionDisplayLayer = targetLayer
        hdrOutputLayerPolicy.apply(to: targetLayer)
        let initialVolume = Double(volume) * 100.0
        let initialMuted = effectiveEngineMuted
        let task = Task { [rate, configuration, initialVolume, initialMuted, subtitleEngine] () throws -> MediaInfo in
            _ = await pending?.result
            await previous?.close()
            previousStaging?.release()
            // Release the previous track and any DVD packet store even if the new open fails.
            try await subtitleEngine?.setEmbeddedTrack(nil)
            try Task.checkCancellation()
            let target = try await source.playbackTarget(
                catalog: catalog, bdmvCatalog: bdmvCatalog, dvdCSSLibraryPath: configuration.dvdCSSLibraryPath
            )
            try Task.checkCancellation()
            if let metal {
                let timeline = target.inputFormat?.playItems
                metal.state.withLock { $0.timeline = timeline }
            }
            await player.attach(displayLayer: targetLayer)
            if let telemetry { await player.setVideoObservation(telemetry) }
            await player.setVolume(initialVolume)
            await player.setMuted(initialMuted)
            await player.setRate(rate)
            let info = try await player.open(target.url, inputFormat: target.inputFormat)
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
            let fieldOrder = await player.videoFieldOrder
            let cropInsets = await player.videoPixelCropInsets
            let videoFormat = await player.videoFormat
            let videoParams = await player.videoParameters
            let landed = await player.lastLandedFrame()
            try Task.checkCancellation()
            guard engine === player else { throw CancellationError() }
            let selectionRevision = subtitleSelectionRevision
            opening = nil
            activeSource = source
            self.bdmvCatalog = source.isBDMVPlaylist ? bdmvCatalog : nil
            let base = info.videoStream?.timeBase ?? Rational(1, 1_000)
            let resolvedStartPTS = start ?? 0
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
            sourceFieldOrder = fieldOrder
            sourcePixelCrop = PixelCrop(
                top: cropInsets.top,
                bottom: cropInsets.bottom,
                left: cropInsets.left,
                right: cropInsets.right
            )
            if let metal, let stream = info.videoStreamIndex {
                let width = landed?.width ?? 0
                let height = landed?.height ?? 0
                let crop = sourcePixelCrop
                let rect = VideoCropRect(x: crop.left, y: crop.top, width: width - crop.left - crop.right,
                                         height: height - crop.top - crop.bottom)
                metal.state.withLock { value in
                    value.source = .init(media: source, stream: Int(stream), base: base, start: resolvedStartPTS,
                                         color: streamColor, crop: crop == .zero ? nil : rect, timeline: value.timeline)
                }
            }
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
            await syncAudioControlsToEngine()
            guard engine === player else { throw CancellationError() }
            await syncDisplayOverrides(reapplyPausedFrame: true)
            guard engine === player else { throw CancellationError() }
            listen(to: player)
            refreshPeaks()
            await prepareSubtitlesAfterOpen(for: player, selectionRevision: selectionRevision)
            guard engine === player else { throw CancellationError() }
            try Task.checkCancellation()
            await syncFollowers(force: true)
            guard engine === player else { throw CancellationError() }
            if configuration.isEnabled(.packetIndex), let demuxer = await player.videoDemuxer,
               let parameters = demuxer.videoParameters {
                let cached = await VideoPacketIndexer.cached(demuxer.store, parameters: parameters)
                guard engine === player else { throw CancellationError() }
                networkIndex = demuxer.mountedShare
                packetIndex = cached
                if cached == nil { startIndexing() }
            }
            try Task.checkCancellation()
            guard engine === player else { throw CancellationError() }
            if let metal, let landed, let entry = makeRingEntry(from: landed) {
                metal.stopped(entry.makeTappedFrame(colorOverride: colorOverride), token: metal.advance())
            }
            return info
        } catch {
            if engine === player {
                metalSession?.advance()
                metalSession = nil
                cancelIndexing()
                dvdStaging = nil
                resetTimeline()
                _ = resetSubtitlesSynchronously()
                opening = nil
                events?.cancel()
                events = nil
                displayOverrideSyncTask?.cancel()
                displayOverrideSyncTask = nil
                audioControlSyncTask?.cancel()
                audioControlSyncTask = nil
                cancelCoalescedSeek()
                engine = nil
                sessionDisplayLayer = nil
                activeSource = nil
                self.bdmvCatalog = nil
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
                staging?.release()
            }
            throw error
        }
    }

    func cancelIndexing() {
        indexing?.cancel()
        indexing = nil
    }

    /// A large index becomes available independently of playback. Callers that
    /// require every packet can explicitly await it, including after a seek.
    public func waitForPacketIndex() async -> VideoPacketIndex? {
        let player = engine
        startIndexing(explicit: true)
        await indexing?.value
        return player === engine ? packetIndex : nil
    }

    func startIndexing(afterSeek: Bool = false, explicit: Bool = false) {
        guard configuration.isEnabled(.packetIndex), let source = activeSource,
              let player = engine, mediaInfo?.videoStreamIndex != nil,
              packetIndex == nil, indexing == nil,
              explicit || !networkIndex || playbackState != .playing else { return }
        let deferScan = !explicit && (afterSeek || networkIndex)
        indexing = Task(priority: .background) { [weak self, weak player] in
            if deferScan { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return }
            let result = try? await PsychoFrameTools.indexVideoPackets(source)
            guard !Task.isCancelled, let self, let player, self.engine === player else { return }
            self.packetIndex = result
            self.indexing = nil
        }
    }

    /// Starts playback on the synchronizer clock. Evicts the decoded frame ring so playback holds no extra frames.
    public func play() async {
        cancelCoalescedSeek()
        guard let engine, opening == nil else { return }
        burstPlayer?.stop()
        atomicToken = nil
        metalSession?.advance(playing: true)
        if networkIndex { cancelIndexing() }
        // Evict all GOP ring-buffer frames on Pause -> Play so normal playback carries zero extra footprint.
        ringBuffer?.evictAll()
        activeFrameRawPTS = nil
        await syncAudioControlsToEngine()
        guard self.engine === engine, opening == nil else { return }
        await engine.play()
        await updateState(from: engine)
        updateSubtitlePlaybackLoop()
        await syncFollowers()
    }

    /// Pauses playback and ends any active A-B range.
    public func pause() async {
        cancelCoalescedSeek()
        cancelActiveRange()
        await pauseTransport()
    }

    func pauseTransport() async {
        guard let engine, opening == nil else { return }
        atomicToken = nil
        let token = metalSession?.advance()
        await engine.pause()
        await updateState(from: engine)
        guard self.engine === engine else { return }
        stopSubtitlePlaybackLoop()
        if networkIndex { startIndexing() }
        await syncFollowers(force: true)
        if let shown = await engine.currentShownFrame(), self.engine === engine {
            if let token, let entry = makeRingEntry(from: shown) {
                metalSession?.stopped(entry.makeTappedFrame(colorOverride: colorOverride), token: token)
            }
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

    func seekTransport(_ time: CMTime, revision: UInt64? = nil) async throws {
        atomicToken = nil
        let token = metalSession?.advance(playing: playbackState == .playing)
        let myRevision = revision ?? beginSeekGeneration(targetSeconds: clampedSecondsIfValid(time))
        defer {
            if self.seekRevision == myRevision {
                self.pendingSeekTargetSeconds = nil
                startIndexing(afterSeek: true)
            }
        }
        burstPlayer?.stop()
        guard let engine, opening == nil else { throw EngineError.notOpen }
        guard time.isNumeric, let target = MediaTime(CMTimeAdd(clock.origin, time)) else {
            throw EngineError.openFailed("Invalid seek time")
        }
        try Task.checkCancellation()
        guard let report = await engine.seekAndWait(.exact(target)) else { throw EngineError.decoderFailed("Seek timed out") }
        guard !report.cancelled, self.engine === engine, self.seekRevision == myRevision else { throw CancellationError() }
        await updateState(from: engine)
        let landed = await engine.lastLandedFrame()
        guard await engine.currentGeneration == report.generation,
              self.engine === engine,
              self.seekRevision == myRevision else { throw CancellationError() }
        if let landed, playbackState != .playing {
            if let token, let entry = makeRingEntry(from: landed) {
                metalSession?.stopped(entry.makeTappedFrame(colorOverride: colorOverride), token: token,
                                      refineRaw: revision == nil)
            }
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
        if let subtitleEngine {
            try? await subtitleEngine.backfill(at: .milliseconds(activeSubtitleTimestampMs()))
            guard self.engine === engine, seekRevision == myRevision else { throw CancellationError() }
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
        await engine.setMuted(effectiveEngineMuted)
        guard self.engine === engine, rate == speed else { return }
        await engine.setRate(speed)
        await syncFollowers()
    }

    /// Sets normalized output volume in `0.0...1.0` and awaits synchronization to the active engine.
    public func setVolume(_ value: Float) async {
        let clamped = Self.clampVolume(value)
        if volume != clamped {
            volume = clamped
        }
        await syncAudioControlsToEngine()
    }

    /// Sets explicit mute state and awaits synchronization to the active engine.
    public func setMuted(_ muted: Bool) async {
        if isMuted != muted {
            isMuted = muted
        }
        await syncAudioControlsToEngine()
    }

    var effectiveEngineMuted: Bool {
        isMuted || configuration.slowMotionAudioPolicy.mutes(at: rate)
    }

    private static func clampVolume(_ value: Float) -> Float {
        value.isFinite ? min(1.0, max(0.0, value)) : 1.0
    }

    private func scheduleAudioControlSync() {
        guard engine != nil else { return }
        audioControlSyncTask?.cancel()
        audioControlSyncTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.syncAudioControlsToEngine()
        }
    }

    func syncAudioControlsToEngine() async {
        guard let engine else { return }
        let targetVolume = Double(volume) * 100.0
        let targetMuted = effectiveEngineMuted
        await engine.setVolume(targetVolume)
        guard self.engine === engine, !Task.isCancelled else { return }
        await engine.setMuted(targetMuted)
    }

    /// Closes the media and returns to idle. The mounted viewport and subtitle layer stay attached.
    public func close() async {
        atomicToken = nil
        metalSession?.advance()
        metalSession = nil
        openRevision &+= 1
        cancelIndexing()
        let staging = dvdStaging
        dvdStaging = nil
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
        audioControlSyncTask?.cancel()
        audioControlSyncTask = nil
        cancelCoalescedSeek()
        engine = nil
        sessionDisplayLayer = nil
        activeSource = nil
        bdmvCatalog = nil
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
        staging?.release()
        for link in linked { await link.controller?.pause() }
    }

    func updateState(from player: PlaybackEngine) async {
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
                    if self.playbackState == .playing {
                        self.ringBuffer?.evictAll()
                        self.activeFrameRawPTS = nil
                    }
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
            hardwareDecoding: decoderPolicy != .forceSoftwareRaw,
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

extension PsychoFrameController {
    /// Samples the shown picture by its presentation timestamp on an independent decode cursor.
    /// Explicit sampling corrections take precedence over the session override.
    public func sampleCurrentFrameColor(at normalizedPoint: CGPoint,
                                        options: ColorSampleOptions = .init()) async throws -> SampledFrameColor {
        guard let engine, let source = activeSource, opening == nil else { throw EngineError.notOpen }
        let revision = seekRevision
        guard let shown = await engine.currentShownFrame(), let pts = rawPTS(for: shown) else {
            throw FrameExtractionError.outOfRange
        }
        guard self.engine === engine, revision == seekRevision else { throw CancellationError() }
        var request = options
        request.colorOverride = options.colorOverride ?? colorOverride
        let time = RationalTime(rawPTS: pts, startPTS: streamStartPTS, timebase: streamTimebase)
        let sample = try await PsychoFrameTools.sampleFrameColor(
            source: source, at: .pts(time), normalizedPoint: normalizedPoint, options: request)
        guard self.engine === engine, revision == seekRevision else { throw CancellationError() }
        return sample
    }
}
