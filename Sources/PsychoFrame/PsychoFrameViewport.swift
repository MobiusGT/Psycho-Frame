import AppKit
import AVFoundation
import SwiftUI

/// Chromeless video and SDR subtitles. One controller presents in one viewport
/// at a time. Moving the viewport leaves the playback clock and renderer intact.
public struct PsychoFrameViewport: View {
    private let controller: PsychoFrameController
    private let onVideoRectChange: ((CGRect) -> Void)?

    /// Reports changes in local points with a top-left origin, including zoom
    /// overflow. Delivery is coalesced after layout so callbacks can update state.
    public init(controller: PsychoFrameController, onVideoRectChange: ((CGRect) -> Void)? = nil) {
        self.controller = controller
        self.onVideoRectChange = onVideoRectChange
    }

    #if DEBUG
    // Per-instance probe for offscreen SwiftUI invalidation tests.
    var onBodyEvaluation: (() -> Void)?
    #endif

    public var body: some View {
        #if DEBUG
        let _ = onBodyEvaluation?()
        #endif
        ViewportSurface(controller: controller, onVideoRectChange: onVideoRectChange)
    }
}

private struct ViewportSurface: NSViewRepresentable {
    let controller: PsychoFrameController
    let onVideoRectChange: ((CGRect) -> Void)?

    func makeNSView(context: Context) -> ViewportHostView {
        ViewportHostView(frame: .zero)
    }

    func updateNSView(_ view: ViewportHostView, context: Context) {
        view.mount(controller, onVideoRectChange: onVideoRectChange)
    }

    static func dismantleNSView(_ view: ViewportHostView, coordinator: ()) {
        view.detach()
    }
}

@MainActor
final class ViewportHostView: NSView {
    private weak var controller: PsychoFrameController?
    private var video: AVSampleBufferDisplayLayer?
    private let subtitles: CALayer = NoActionCALayer()
    private var onVideoRectChange: ((CGRect) -> Void)?
    private var lastReportedRect: CGRect = .zero
    private var pendingReport: Task<Void, Never>?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let container = CALayer()
        container.isGeometryFlipped = true
        clipsToBounds = true
        layer = container
        wantsLayer = true
        // Keep `subtitles.isGeometryFlipped == false`: `container` is already top-down, and
        // `CALayer.isGeometryFlipped` flips relative to its superlayer (flipping again inverts Y).
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func mount(_ controller: PsychoFrameController, onVideoRectChange: ((CGRect) -> Void)?) {
        if self.controller === controller {
            self.onVideoRectChange = onVideoRectChange
            return
        }
        detach()
        let display = controller.sessionDisplayLayer ?? controller.displayLayer ?? AVSampleBufferDisplayLayer()
        controller.viewportHost?.detach()
        self.controller = controller
        self.onVideoRectChange = onVideoRectChange
        controller.viewportHost = self
        video = display

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        display.preferredDynamicRange = .high
        display.preventsDisplaySleepDuringVideoPlayback = false
        // Cancel the container's geometry flip on the video layer so `display.contentsAreFlipped()`
        // stays false; otherwise macOS AVSampleBufferDisplayLayer inverts asymmetric vertical
        // CleanAperture offsets. Video orientation and rotations are unaffected.
        display.isGeometryFlipped = true
        layer?.addSublayer(display)
        layer?.addSublayer(subtitles)
        subtitles.frame = .zero
        controller.attach(subtitleLayer: subtitles)
        controller.attach(displayLayer: display)
        updateSurface()
    }

    func detach() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        pendingReport?.cancel()
        pendingReport = nil
        onVideoRectChange = nil
        if let controller, controller.viewportHost === self {
            controller.viewportHost = nil
            if controller.subtitleLayerHost?.container === subtitles {
                controller.subtitleLayerHost?.detach()
                controller.subtitleLayerHost = nil
            }
            if controller.displayLayer === video { controller.displayLayer = nil }
            controller.updateViewportContainerSize(.zero)
        }
        self.controller = nil
        video?.isGeometryFlipped = false
        video?.removeFromSuperlayer()
        video = nil
        subtitles.removeFromSuperlayer()
    }

    override func layout() {
        super.layout()
        updateSurface()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(screenChanged(_:)),
                               name: NSWindow.didChangeScreenNotification, object: window)
        }
        updateSurface()
    }

    @objc private func screenChanged(_ notification: Notification) {
        updateSurface()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateSurface()
    }

    private func updateSurface() {
        guard let controller, let video else { return }
        let scale = window?.backingScaleFactor ?? layer?.contentsScale ?? 1
        guard controller.subtitleLayerHost?.viewportSize != bounds.size || video.contentsScale != scale else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        video.contentsScale = scale
        subtitles.contentsScale = scale
        controller.subtitleLayerHost?.contentLayer.contentsScale = scale
        controller.subtitleLayerHost?.viewportSize = bounds.size
        let previousRect = controller.videoContentRect
        controller.updateViewportContainerSize(bounds.size)
        // Changed rects were applied synchronously by the controller.
        if previousRect == controller.videoContentRect { alignLayers() }
    }

    func applyFilter(_ filter: CALayerContentsFilter) {
        subtitles.magnificationFilter = filter
        subtitles.minificationFilter = filter
        controller?.subtitleLayerHost?.contentLayer.magnificationFilter = filter
        controller?.subtitleLayerHost?.contentLayer.minificationFilter = filter
    }

    func alignLayers() {
        guard let controller, let video else { return }
        let rect = controller.videoContentRect
        let rotation = controller.viewportGeometry?.video.rotation ?? 0
        let quarterTurn = rotation == 90 || rotation == 270
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        video.bounds = CGRect(origin: .zero, size: quarterTurn ? CGSize(width: rect.height, height: rect.width) : rect.size)
        video.position = CGPoint(x: rect.midX, y: rect.midY)
        video.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(rotation) * .pi / 180))
        subtitles.frame = rect
        // Reposition the last bitmap immediately while libass rerasterizes.
        controller.subtitleLayerHost?.display(controller.lastSubtitleOverlay, geometry: nil)
        guard onVideoRectChange != nil, pendingReport == nil, rect != lastReportedRect else { return }
        pendingReport = Task { [weak self] in
            guard !Task.isCancelled, let self, let controller = self.controller else { return }
            self.pendingReport = nil
            let current = controller.videoContentRect
            guard current != self.lastReportedRect else { return }
            self.lastReportedRect = current
            self.onVideoRectChange?(current)
        }
    }
}
