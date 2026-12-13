import CoreGraphics
import QuartzCore

/// `CALayer` subclass that suppresses all implicit Core Animation actions unconditionally so
/// per-frame subtitle updates never interpolate frame, bounds, position, contents, or visibility.
final class NoActionCALayer: CALayer {
    static var disabledActions: [String: any CAAction] {
        [
            "bounds": NSNull(),
            "contents": NSNull(),
            "contentsHeadroom": NSNull(),
            "contentsRect": NSNull(),
            "contentsScale": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "onOrderIn": NSNull(),
            "onOrderOut": NSNull(),
            "opacity": NSNull(),
            "position": NSNull(),
            "preferredDynamicRange": NSNull(),
            "sublayers": NSNull(),
            "transform": NSNull(),
        ]
    }

    override init() {
        super.init()
        actions = Self.disabledActions
    }

    override init(layer: Any) {
        super.init(layer: layer)
        actions = Self.disabledActions
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func action(forKey event: String) -> (any CAAction)? {
        NSNull()
    }
}

/// Main-actor `CALayer` host for `PsychoFrameController` subtitle overlays.
///
/// Enforces macOS 27 SDR standard dynamic range isolation (`preferredDynamicRange = .standard`,
/// `contentsHeadroom = 1.0`) so `#FFFFFF` sRGB subtitle textures stay anchored to SDR reference
/// white over sibling `AVSampleBufferDisplayLayer` instances playing HDR10 (PQ) or HLG video.
@MainActor
final class SubtitleOverlayHost {
    private struct DisplaySnapshot: Equatable {
        let imageID: ObjectIdentifier
        let frame: CGRect
        let scale: CGFloat
        let policy: SubtitleDynamicRangePolicy
    }

    weak var container: CALayer?
    let contentLayer: CALayer = NoActionCALayer()
    private var lastDisplayed: DisplaySnapshot?

    init(container: CALayer, policy: SubtitleDynamicRangePolicy) {
        self.container = container
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        contentLayer.anchorPoint = .zero
        contentLayer.isHidden = true
        policy.apply(to: container)
        policy.apply(to: contentLayer)
        container.addSublayer(contentLayer)
    }

    // A viewport sizes the overlay to the fitted video itself. Keep the outer
    // size for libass raster selection, and place the bitmap in local bounds.
    var viewportSize: CGSize?

    var containerSize: CGSize {
        viewportSize ?? container?.bounds.size ?? .zero
    }

    var backingScale: CGFloat {
        max(1.0, container?.contentsScale ?? 1.0)
    }

    func applyDynamicRangePolicy(_ policy: SubtitleDynamicRangePolicy) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if let container {
            policy.apply(to: container)
        }
        policy.apply(to: contentLayer)
    }

    func display(_ output: RenderedSubtitleOutput?, geometry: ViewportGeometry?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let container else {
            lastDisplayed = nil
            contentLayer.contents = nil
            contentLayer.isHidden = true
            return
        }

        if let policy = output?.dynamicRangePolicy {
            policy.apply(to: container)
            policy.apply(to: contentLayer)
        }

        let bounds = container.bounds
        guard let output,
              let bitmap = output.bitmap,
              output.renderWidth > 0,
              output.renderHeight > 0,
              bounds.width > 0,
              bounds.height > 0 else {
            lastDisplayed = nil
            contentLayer.contents = nil
            contentLayer.isHidden = true
            return
        }

        let contentRect = viewportSize == nil ? geometry?.videoContentRect(in: bounds.size) ?? bounds : bounds
        guard contentRect.width > 0, contentRect.height > 0 else {
            lastDisplayed = nil
            contentLayer.contents = nil
            contentLayer.isHidden = true
            return
        }

        let scale = max(container.contentsScale, 1.0)
        let rect = bitmap.rect
        let renderW = CGFloat(output.renderWidth)
        let renderH = CGFloat(output.renderHeight)

        let rawLeft = contentRect.minX + (CGFloat(rect.x) / renderW) * contentRect.width
        let rawRight = contentRect.minX + (CGFloat(rect.maxX) / renderW) * contentRect.width
        let rawTop = contentRect.minY + (CGFloat(rect.y) / renderH) * contentRect.height
        let rawBottom = contentRect.minY + (CGFloat(rect.maxY) / renderH) * contentRect.height

        // Snap each edge independently onto the backing pixel grid so tight-cropped glyph
        // ascender/descender or karaoke changes keep a rock-steady vertical baseline.
        let snappedLeft = (rawLeft * scale).rounded() / scale
        let snappedRight = (rawRight * scale).rounded() / scale
        let snappedTop = (rawTop * scale).rounded() / scale
        let snappedBottom = (rawBottom * scale).rounded() / scale
        let snappedW = max(1.0 / scale, snappedRight - snappedLeft)
        let snappedH = max(1.0 / scale, snappedBottom - snappedTop)

        // Use cumulative `contentsAreFlipped()` rather than local `isGeometryFlipped`, because
        // `isGeometryFlipped` toggles relative to superlayers in Core Animation.
        let layerY: CGFloat
        if container.contentsAreFlipped() {
            layerY = snappedTop
        } else {
            layerY = ((bounds.height - snappedBottom) * scale).rounded() / scale
        }

        let targetFrame = CGRect(x: snappedLeft, y: layerY, width: snappedW, height: snappedH)
        let snapshot = DisplaySnapshot(
            imageID: ObjectIdentifier(bitmap.image),
            frame: targetFrame,
            scale: scale,
            policy: output.dynamicRangePolicy
        )
        if lastDisplayed == snapshot, !contentLayer.isHidden {
            return
        }
        lastDisplayed = snapshot

        contentLayer.contentsScale = scale
        contentLayer.frame = targetFrame
        contentLayer.contents = bitmap.image
        contentLayer.isHidden = false
    }

    func clear() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        lastDisplayed = nil
        contentLayer.contents = nil
        contentLayer.isHidden = true
    }

    func detach() {
        clear()
        contentLayer.removeFromSuperlayer()
        container = nil
    }
}
