import AVFoundation
import CoreGraphics
import QuartzCore
import ReelCore
import ReelEngine

extension PsychoFrameController {
    /// Unmounts the viewport and closes playback. Use `close()` alone to keep
    /// the surface mounted for another open.
    public func teardown() async {
        viewportHost?.detach()
        subtitleLayerHost?.detach()
        subtitleLayerHost = nil
        displayLayer = nil
        subtitleEngineCreationTask?.cancel()
        subtitleEngineCreationTask = nil
        subtitleEngine = nil
        await close()
    }

    /// Current pure `ViewportGeometry` snapshot for the open video, or `nil` when no video is open.
    public var viewportGeometry: ViewportGeometry? {
        guard let video = mediaInfo?.videoStream?.video, video.width > 0, video.height > 0 else { return nil }
        let descriptor = VideoGeometry(
            codedSize: VideoSize(width: video.width, height: video.height),
            pixelCrop: sourcePixelCrop,
            sampleAspectRatio: video.pixelAspect ?? Rational(1, 1),
            rotation: video.rotation
        )
        return ViewportGeometry(video: descriptor, policy: viewportDisplayPolicy, transform: viewportTransform)
    }

    /// Updates the host viewport container dimensions and publishes the recalculated `videoContentRect`.
    public func updateViewportContainerSize(_ size: CGSize) {
        let sanitized = CGSize(
            width: size.width.isFinite ? max(0, size.width) : 0,
            height: size.height.isFinite ? max(0, size.height) : 0
        )
        viewportContainerSize = sanitized
        recomputeVideoContentRect()
        scheduleSubtitleRefresh()
    }

    /// Computes exact post-crop, SAR-aware, zoom/pan-adjusted video rect inside `containerSize`.
    public func videoContentRect(in containerSize: CGSize) -> CGRect {
        viewportGeometry?.videoContentRect(in: containerSize) ?? .zero
    }

    /// Maps a point in container view coordinates (top-left origin) to coded video pixel coordinates.
    public func viewPointToVideoPixel(_ point: CGPoint, containerSize: CGSize) -> CGPoint? {
        viewportGeometry?.viewPointToVideoPixel(point, containerSize: containerSize)
    }

    /// Maps coded video pixel coordinates (top-left origin) to container view coordinates.
    public func videoPixelToViewPoint(_ pixel: CGPoint, containerSize: CGSize) -> CGPoint? {
        viewportGeometry?.videoPixelToViewPoint(pixel, containerSize: containerSize)
    }

    /// Maps a container view point directly into ASS `PlayResX x PlayResY` subtitle script coordinates.
    public func viewPointToPlayRes(_ point: CGPoint, containerSize: CGSize, playRes: CGSize) -> CGPoint? {
        viewportGeometry?.viewPointToPlayRes(point, containerSize: containerSize, playRes: playRes)
    }

    /// Awaits synchronization of active `colorOverride` and `viewportDisplayPolicy` overrides to `VideoOutput`.
    @discardableResult
    public func syncDisplayOverrides(reapplyPausedFrame: Bool = true) async -> Bool {
        await syncDisplayOverrides(reapplyPausedFrame: reapplyPausedFrame, refreshingPausedFrame: false)
    }

    /// `refreshingPausedFrame` re-presents the paused frame even when the overrides did not change
    /// (an HDR output toggle changes only the layer, not the pixel buffer attachments).
    @discardableResult
    func syncDisplayOverrides(reapplyPausedFrame: Bool, refreshingPausedFrame: Bool) async -> Bool {
        guard let engine, opening == nil else { return false }
        let startSeekRevision = seekRevision
        let overrides = buildDisplayOverrides()
        let changed = overrides != lastSyncedDisplayOverrides
        lastSyncedDisplayOverrides = overrides
        await engine.setDisplayOverrides(overrides)
        guard self.engine === engine, !Task.isCancelled else { return false }
        guard changed || refreshingPausedFrame, reapplyPausedFrame,
              self.seekRevision == startSeekRevision,
              self.pendingSeekTargetSeconds == nil,
              playbackState == .paused || playbackState == .ready,
              let current = await engine.currentShownFrame() else { return true }
        guard self.engine === engine, !Task.isCancelled,
              self.seekRevision == startSeekRevision,
              self.pendingSeekTargetSeconds == nil,
              playbackState == .paused || playbackState == .ready else { return false }
        return await engine.presentCachedFrame(current) != nil
    }

    func recomputeVideoContentRect() {
        videoContentRect = videoContentRect(in: viewportContainerSize)
    }

    func applyLayerDisplayPolicy() {
        guard let layer = displayLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let filter: CALayerContentsFilter = viewportDisplayPolicy.scalingFilter == .nearest ? .nearest : .linear
        layer.magnificationFilter = filter
        layer.minificationFilter = filter
        // The viewport already fits the clean aperture and SAR exactly once.
        layer.videoGravity = viewportHost == nil ? .resizeAspect : .resize
        viewportHost?.applyFilter(filter)
        hdrOutputLayerPolicy.apply(to: layer)
    }

    func scheduleDisplayOverridesSync(reapplyPausedFrame: Bool, refreshingPausedFrame: Bool = false) {
        guard engine != nil, opening == nil else { return }
        displayOverrideSyncTask?.cancel()
        displayOverrideSyncTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.syncDisplayOverrides(reapplyPausedFrame: reapplyPausedFrame, refreshingPausedFrame: refreshingPausedFrame)
        }
    }

    private func buildDisplayOverrides() -> VideoOutput.DisplayOverrides? {
        var overrides = VideoOutput.DisplayOverrides()
        if let color = colorOverride, !color.isEmpty {
            overrides.colorPrimaries = color.primaries?.cvAttachment
            overrides.transferFunction = color.transfer?.cvAttachment
            overrides.gammaLevel = color.transfer?.gammaLevel
            overrides.yCbCrMatrix = color.matrix?.cvAttachment
        }
        if let geom = viewportGeometry {
            let display = geom.displayGeometryOverrides()
            overrides.removeCleanAperture = display.removeCleanAperture
            overrides.cleanAperture = display.cleanAperture
            overrides.pixelAspectRatio = display.aspectRatio
        }
        return overrides.isIdentity ? nil : overrides
    }
}
