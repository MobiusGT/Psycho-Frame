import CoreGraphics
import CoreMedia
import Foundation
import QuartzCore
import ReelCore
import ReelEngine

/// Adapter wiring a controller's isolated `PsychoFrameSubtitleEngine` into M3B's off-clock
/// `SubtitleFrameCompositor` seam without disturbing the live clock, layer, or paused frame.
final class LiveSubtitleFrameCompositor: SubtitleFrameCompositor {
    private let engine: PsychoFrameSubtitleEngine
    private let isVideoHDR: Bool

    init(engine: PsychoFrameSubtitleEngine, isVideoHDR: Bool) {
        self.engine = engine
        self.isVideoHDR = isVideoHDR
    }

    func composite(_ image: CGImage, at time: RationalTime, packets: [Packet]) async throws -> CGImage {
        try Task.checkCancellation()
        let seconds = time.cmTime.isNumeric ? max(0, time.cmTime.seconds) : 0
        let timestampMs = Int64((seconds * 1_000.0).rounded(.down))
        return try await engine.composite(onto: image, atMs: timestampMs, isVideoHDR: isVideoHDR, packets: packets)
    }
}

extension PsychoFrameController {
    /// Active SDR-over-HDR reference-white compositing policy for this controller's subtitle layer.
    /// `isVideoHDR` is `false` while ``hdrOutputEnabled`` tone-maps HDR video into SDR.
    public var subtitleDynamicRangePolicy: SubtitleDynamicRangePolicy {
        SubtitleDynamicRangePolicy(
            referenceWhiteNits: configuration.subtitleReferenceWhiteNits,
            isVideoHDR: displayedVideoIsHDR
        )
    }

    var effectiveVideoIsHDR: Bool {
        streamColor.applying(colorOverride).isHDR
    }

    /// Attaches a `CALayer` overlay surface for live subtitle rendering, enforcing macOS 27
    /// standard dynamic range (`preferredDynamicRange = .standard`, `contentsHeadroom = 1.0`).
    public func attach(subtitleLayer: CALayer) {
        subtitleLayerHost?.detach()
        let host = SubtitleOverlayHost(container: subtitleLayer, policy: subtitleDynamicRangePolicy)
        subtitleLayerHost = host
        if viewportContainerSize == .zero, subtitleLayer.bounds.width > 0, subtitleLayer.bounds.height > 0 {
            viewportContainerSize = subtitleLayer.bounds.size
            recomputeVideoContentRect()
        }
        scheduleSubtitleRefresh()
    }

    /// Parses and installs an in-memory `.ass` script into `.primary` or `.secondary` with zero
    /// disk I/O, keeping the other slot resident in memory for instant A/B swap.
    public func setLiveASSOverride(_ assScript: String?, slot: LiveASSSlot = .primary) async throws {
        try requireCapability(.liveASSOverride)
        subtitleRevision &+= 1
        let subEngine = try await ensureSubtitleEngine()
        try await subEngine.setLiveASSOverride(assScript, slot: slot)
        subtitleRevision &+= 1
        await refreshActiveSubtitles()
        updateSubtitlePlaybackLoop()
    }

    /// Switches the active live `.ass` slot (`.primary` vs. `.secondary`) with zero re-parsing and
    /// immediately re-renders the current frame.
    public func setActiveLiveASSSlot(_ slot: LiveASSSlot) async {
        guard configuration.isEnabled(.liveASSOverride) else { return }
        activeLiveASSSlot = slot
        subtitleRevision &+= 1
        guard let subEngine = subtitleEngine else { return }
        await subEngine.setActiveLiveASSSlot(slot)
        subtitleRevision &+= 1
        await refreshActiveSubtitles()
        updateSubtitlePlaybackLoop()
    }

    /// Registers custom `.ttf`/`.otf`/`.ttc` fonts directly into this controller's isolated
    /// `ASS_Library` (`ass_add_font`) alongside embedded MKV font attachments without touching
    /// system font directories.
    public func registerFonts(_ fonts: [FontSource]) async throws {
        try requireCapability(.liveASSOverride)
        guard !fonts.isEmpty else { return }
        let resolved = try await ContainerSubtitleLoader.resolveFontSources(fonts)
        try Task.checkCancellation()
        let subEngine = try await ensureSubtitleEngine()
        try await subEngine.registerFonts(resolved)
        subtitleRevision &+= 1
        await refreshActiveSubtitles()
    }

    /// Clears user-registered custom fonts from this controller's `ASS_Library` while preserving
    /// embedded MKV font attachments and resident `.primary`/`.secondary` tracks.
    public func clearRegisteredFonts() async {
        guard configuration.isEnabled(.liveASSOverride), let subEngine = subtitleEngine else { return }
        try? await subEngine.clearRegisteredFonts()
        subtitleRevision &+= 1
        await refreshActiveSubtitles()
    }

    /// Selects an embedded container subtitle stream (text `.ass`/`.srt`/`.vtt`/`.tx3g` or bitmap
    /// PGS/VobSub/DVB), or passes `nil` to deselect embedded subtitles without disturbing live
    /// in-memory `.ass` overrides.
    public func selectSubtitleTrack(_ trackID: StreamID?) async throws {
        guard let player = engine, opening == nil, let info = mediaInfo else { throw EngineError.notOpen }
        // Layout and live ASS edits invalidate renders, but do not supersede a track load.
        subtitleSelectionRevision &+= 1
        let revision = subtitleSelectionRevision

        guard let trackID else {
            subtitleRevision &+= 1
            selectedSubtitleTrackID = nil
            tracks?.selectedSubtitle = .off
            if let subEngine = subtitleEngine {
                try? await subEngine.setEmbeddedTrack(nil)
                guard engine === player, revision == subtitleSelectionRevision else { return }
                await refreshActiveSubtitles()
                updateSubtitlePlaybackLoop()
            }
            return
        }

        guard let track = tracks?.subtitles.first(where: { $0.id == .embedded(streamIndex: trackID) }) else {
            throw TimelineError.invalidTrack
        }
        let isSupportedText = track.format == .ass || track.format == .srt || track.format == .vtt || track.format == .tx3g
        guard isSupportedText || track.format.isBitmap else {
            throw SubtitleError.unsupportedFormat(track.format.rawValue)
        }

        let currentSource = activeSource ?? .file(info.url)
        let origin = MediaTime(clock.origin) ?? .zero
        guard let demuxer = await player.videoDemuxer,
              let parameters = demuxer.streamParameters[trackID] else { throw TimelineError.invalidTrack }
        let videoSize = info.videoStream?.video
        let payload = EmbeddedSubtitleTrack(
            store: demuxer.store,
            parameters: parameters,
            format: track.format,
            matroska: info.formatName.contains("matroska"),
            title: track.title,
            language: track.language,
            origin: max(.zero, origin),
            source: currentSource,
            cssPath: configuration.dvdCSSLibraryPath,
            fallbackCanvasWidth: videoSize?.width ?? 0,
            fallbackCanvasHeight: videoSize?.height ?? 0
        )
        try Task.checkCancellation()
        guard engine === player, revision == subtitleSelectionRevision else { throw CancellationError() }
        let subEngine = try await ensureSubtitleEngine()
        try Task.checkCancellation()
        guard engine === player, revision == subtitleSelectionRevision else { throw CancellationError() }
        try await subEngine.setEmbeddedTrack(payload)
        if let position = MediaTime(clock.currentTime), position > .zero {
            try? await subEngine.backfill(at: position)
        }
        guard engine === player, revision == subtitleSelectionRevision else { throw CancellationError() }

        subtitleRevision &+= 1
        selectedSubtitleTrackID = trackID
        tracks?.selectedSubtitle = .embedded(streamIndex: trackID)
        await refreshActiveSubtitles()
        updateSubtitlePlaybackLoop()
    }

    /// Toggles embedded track visibility and live in-memory `.ass` override visibility
    /// independently without unloading tracks or losing resident slot state.
    public func setSubtitleVisibility(embedded: Bool, liveOverride: Bool) async {
        embeddedSubtitlesVisible = embedded
        liveASSOverrideVisible = liveOverride
        tracks?.subtitlesVisible = embedded
        subtitleRevision &+= 1
        guard let subEngine = subtitleEngine else { return }
        await subEngine.setVisibility(embedded: embedded, liveOverride: liveOverride)
        subtitleRevision &+= 1
        await refreshActiveSubtitles()
        updateSubtitlePlaybackLoop()
    }

    /// Returns the tight rendered `sRGB` subtitle bitmap for the current frame, or `nil` when no
    /// subtitle is active or visible.
    public func currentSubtitleBitmap() async -> SubtitleBitmap? {
        guard subtitleEngine != nil else { return nil }
        await refreshActiveSubtitles()
        return lastSubtitleOverlay?.bitmap
    }

    /// Returns an 8-bit `sRGB` `CGImage` sized to the active video pixel canvas with the current
    /// frame's rendered subtitle positioned accurately over transparency, or `nil` when nothing is visible.
    public func currentSubtitleOverlayImage() async -> CGImage? {
        guard subtitleEngine != nil else { return nil }
        await refreshActiveSubtitles()
        guard let output = lastSubtitleOverlay,
              let bitmap = output.bitmap,
              output.renderWidth > 0,
              output.renderHeight > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: output.renderWidth,
                  height: output.renderHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: output.renderWidth * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        let rect = bitmap.rect
        ctx.draw(bitmap.image, in: CGRect(x: rect.x, y: output.renderHeight - rect.maxY, width: rect.width, height: rect.height))
        return ctx.makeImage()
    }

    /// Returns isolated diagnostics from this controller's per-instance `libass` engine, or `nil`
    /// when no subtitle engine has been initialized.
    public func subtitleDiagnostics() async -> SubtitleEngineDiagnostics? {
        await subtitleEngine?.diagnostics()
    }

    // MARK: - Internal Engine Lifecycle & Rendering

    func ensureSubtitleEngine() async throws -> PsychoFrameSubtitleEngine {
        let subEngine: PsychoFrameSubtitleEngine
        if let existing = subtitleEngine {
            subEngine = existing
        } else {
            let creationTask: Task<PsychoFrameSubtitleEngine, Error>
            if let existingTask = subtitleEngineCreationTask {
                creationTask = existingTask
            } else {
                let referenceWhite = configuration.subtitleReferenceWhiteNits
                let slot = activeLiveASSSlot
                let visibility = SubtitleVisibility(embedded: embeddedSubtitlesVisible, liveOverride: liveASSOverrideVisible)
                let task = Task {
                    try await PsychoFrameSubtitleEngine.make(
                        referenceWhiteNits: referenceWhite,
                        activeSlot: slot,
                        visibility: visibility
                    )
                }
                subtitleEngineCreationTask = task
                creationTask = task
            }
            let created: PsychoFrameSubtitleEngine
            do {
                created = try await creationTask.value
            } catch {
                if subtitleEngineCreationTask == creationTask {
                    subtitleEngineCreationTask = nil
                }
                throw error
            }
            if let existing = subtitleEngine {
                subEngine = existing
            } else {
                guard subtitleEngineCreationTask == creationTask else {
                    throw CancellationError()
                }
                subtitleEngineCreationTask = nil
                subtitleEngine = created
                subEngine = created
                // Sync any slot or visibility changes made while initialization ran off the main actor.
                await created.setActiveLiveASSSlot(activeLiveASSSlot)
                await created.setVisibility(embedded: embeddedSubtitlesVisible, liveOverride: liveASSOverrideVisible)
            }
        }
        syncSubtitleCompositor()
        try await loadEmbeddedFontsIfNeeded(into: subEngine)
        return subEngine
    }

    func syncSubtitleCompositor() {
        guard let subEngine = subtitleEngine else {
            subtitleCompositor = nil
            return
        }
        subtitleCompositor = LiveSubtitleFrameCompositor(engine: subEngine, isVideoHDR: effectiveVideoIsHDR)
    }

    func loadEmbeddedFontsIfNeeded(into subEngine: PsychoFrameSubtitleEngine) async throws {
        guard let info = mediaInfo else { return }
        let currentSource = activeSource ?? .file(info.url)
        guard loadedEmbeddedFontSource != currentSource else { return }
        guard info.streams.contains(where: { $0.kind == .attachment }) else {
            try await subEngine.setEmbeddedFonts([])
            if (activeSource ?? mediaInfo.map { .file($0.url) }) == currentSource, subtitleEngine === subEngine {
                loadedEmbeddedFontSource = currentSource
            }
            return
        }
        guard let demuxer = await engine?.videoDemuxer else { throw EngineError.notOpen }
        let fonts = try await ContainerSubtitleLoader.extractEmbeddedFonts(from: demuxer)
        try Task.checkCancellation()
        guard (activeSource ?? mediaInfo.map { .file($0.url) }) == currentSource, subtitleEngine === subEngine else { return }
        try await subEngine.setEmbeddedFonts(fonts)
        if (activeSource ?? mediaInfo.map { .file($0.url) }) == currentSource, subtitleEngine === subEngine {
            loadedEmbeddedFontSource = currentSource
        }
    }

    func activeSubtitleTimestampMs() -> Int64 {
        if playbackState != .playing, let raw = activeFrameRawPTS {
            let ms = RationalTime(rawPTS: raw, startPTS: streamStartPTS, timebase: streamTimebase).milliseconds
            return max(0, Int64(ms.rounded(.down)))
        }
        let t = clock.currentTime
        guard t.isNumeric else { return 0 }
        return max(0, Int64((t.seconds * 1_000.0).rounded(.down)))
    }

    func activeSubtitleRenderGeometry() -> SubtitleRenderGeometry? {
        guard let geometry = viewportGeometry else { return nil }
        if let host = subtitleLayerHost, host.containerSize.width > 0, host.containerSize.height > 0 {
            return SubtitleRenderGeometry.resolve(
                geometry: geometry,
                containerSize: host.containerSize,
                backingScale: host.backingScale
            )
        }
        return SubtitleRenderGeometry.resolve(geometry: geometry, containerSize: nil, backingScale: 1.0)
    }

    func refreshActiveSubtitles(atMsOverride: Int64? = nil) async {
        guard let subEngine = subtitleEngine else { return }
        subtitleRenderGeneration &+= 1
        let renderGen = subtitleRenderGeneration
        let stateRevision = subtitleRevision
        syncSubtitleCompositor()
        let policy = subtitleDynamicRangePolicy
        subtitleLayerHost?.applyDynamicRangePolicy(policy)

        guard opening == nil,
              let renderGeometry = activeSubtitleRenderGeometry(),
              let geometry = viewportGeometry else {
            subtitleCompletedGeneration = max(subtitleCompletedGeneration, renderGen)
            lastSubtitleOverlay = nil
            subtitleLayerHost?.clear()
            if !renderedSubtitleRects.isEmpty {
                renderedSubtitleRects = []
            }
            return
        }

        let includeRects = configuration.isEnabled(.subtitleBoundingRects)
        let timestampMs = atMsOverride ?? activeSubtitleTimestampMs()
        let output = await subEngine.renderFrame(
            atMs: timestampMs,
            geometry: renderGeometry,
            isVideoHDR: displayedVideoIsHDR,
            includeBoundingRects: includeRects,
            allowCache: true
        )
        guard subtitleEngine === subEngine,
              stateRevision == subtitleRevision,
              renderGen > subtitleCompletedGeneration else { return }
        subtitleCompletedGeneration = renderGen
        lastSubtitleOverlay = output
        subtitleLayerHost?.display(output, geometry: geometry)
        if includeRects {
            if renderedSubtitleRects != output.rects {
                renderedSubtitleRects = output.rects
            }
        } else if !renderedSubtitleRects.isEmpty {
            renderedSubtitleRects = []
        }
    }

    func scheduleSubtitleRefresh() {
        guard subtitleEngine != nil else { return }
        subtitleRevision &+= 1
        subtitleRefreshTask?.cancel()
        subtitleRefreshTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.refreshActiveSubtitles()
        }
    }

    func updateSubtitlePlaybackLoop() {
        guard let subEngine = subtitleEngine, playbackState == .playing, opening == nil else {
            stopSubtitlePlaybackLoop()
            return
        }
        guard subtitlePlaybackTask == nil else { return }
        subtitlePlaybackLoopID &+= 1
        let loopID = subtitlePlaybackLoopID
        subtitlePlaybackTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled,
                  self.subtitlePlaybackLoopID == loopID,
                  self.playbackState == .playing,
                  self.subtitleEngine === subEngine {
                if await subEngine.hasActiveVisibleSubtitles() {
                    guard !Task.isCancelled, self.subtitlePlaybackLoopID == loopID else { break }
                    await self.refreshActiveSubtitles()
                } else {
                    if self.subtitlePlaybackLoopID == loopID {
                        self.stopSubtitlePlaybackLoop()
                    }
                    return
                }
                do {
                    try await Task.sleep(for: .milliseconds(16), tolerance: .milliseconds(4))
                } catch {
                    break
                }
            }
            if let self, self.subtitlePlaybackLoopID == loopID {
                self.subtitlePlaybackTask = nil
            }
        }
    }

    func stopSubtitlePlaybackLoop() {
        subtitlePlaybackLoopID &+= 1
        subtitlePlaybackTask?.cancel()
        subtitlePlaybackTask = nil
    }

    func resetSubtitlesBeforeOpen() {
        subtitleRevision &+= 1
        subtitleRenderGeneration &+= 1
        subtitleCompletedGeneration = subtitleRenderGeneration
        stopSubtitlePlaybackLoop()
        subtitleRefreshTask?.cancel()
        subtitleRefreshTask = nil
        selectedSubtitleTrackID = nil
        loadedEmbeddedFontSource = nil
        lastSubtitleOverlay = nil
        subtitleLayerHost?.clear()
        if !renderedSubtitleRects.isEmpty {
            renderedSubtitleRects = []
        }
    }

    func prepareSubtitlesAfterOpen(for player: PlaybackEngine, selectionRevision: UInt64) async {
        guard selectionRevision == subtitleSelectionRevision else { return }
        if let subEngine = subtitleEngine {
            try? await loadEmbeddedFontsIfNeeded(into: subEngine)
            guard engine === player, selectionRevision == subtitleSelectionRevision else { return }
            await refreshActiveSubtitles()
            guard engine === player, selectionRevision == subtitleSelectionRevision else { return }
            updateSubtitlePlaybackLoop()
        }
        let policy = configuration.embeddedSubtitlePolicy
        guard policy != .off, let subtitles = tracks?.subtitles else { return }
        let candidates = subtitles.lazy.filter { !$0.isExternal && $0.isSupported && $0.format != .other }
        let preferred = policy == .respectDefaultFlags ? candidates.first(where: \.isDefault) : nil
        guard case .embedded(let index) = (preferred ?? candidates.first(where: \.isForced))?.id else { return }
        if !embeddedSubtitlesVisible {
            await setSubtitleVisibility(embedded: true, liveOverride: liveASSOverrideVisible)
            guard engine === player, selectionRevision == subtitleSelectionRevision else { return }
        }
        // A damaged optional track should not prevent video playback. Explicit selection reports errors.
        try? await selectSubtitleTrack(index)
    }

    func resetSubtitlesSynchronously() -> PsychoFrameSubtitleEngine? {
        subtitleRevision &+= 1
        subtitleRenderGeneration &+= 1
        subtitleCompletedGeneration = subtitleRenderGeneration
        stopSubtitlePlaybackLoop()
        subtitleRefreshTask?.cancel()
        subtitleRefreshTask = nil
        selectedSubtitleTrackID = nil
        loadedEmbeddedFontSource = nil
        lastSubtitleOverlay = nil
        subtitleLayerHost?.clear()
        if !renderedSubtitleRects.isEmpty {
            renderedSubtitleRects = []
        }
        subtitleCompositor = nil
        return subtitleEngine
    }

    func applyEngineTrackState(_ selection: TrackState?) {
        guard var next = selection else {
            tracks = nil
            return
        }
        next.selectedSubtitle = selectedSubtitleTrackID.map { .embedded(streamIndex: $0) } ?? .off
        next.subtitlesVisible = embeddedSubtitlesVisible
        tracks = next
    }
}
