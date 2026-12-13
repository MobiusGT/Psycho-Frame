import CoreGraphics
import QuartzCore

/// Main-actor `CALayer` host for `PsychoFrameController` subtitle overlays.
///
/// Enforces macOS 27 SDR standard dynamic range isolation (`preferredDynamicRange = .standard`,
/// `contentsHeadroom = 1.0`) so `#FFFFFF` sRGB subtitle textures stay anchored to SDR reference
/// white over sibling `AVSampleBufferDisplayLayer` instances playing HDR10 (PQ) or HLG video.
@MainActor
final class SubtitleOverlayHost {
    weak var container: CALayer?
    let contentLayer = CALayer()

    init(container: CALayer, policy: SubtitleDynamicRangePolicy) {
        self.container = container
        contentLayer.anchorPoint = .zero
        contentLayer.isHidden = true
        contentLayer.actions = [
            "contents": NSNull(),
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
        ]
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
            contentLayer.contents = nil
            contentLayer.isHidden = true
            return
        }

        let contentRect = viewportSize == nil ? geometry?.videoContentRect(in: bounds.size) ?? bounds : bounds
        guard contentRect.width > 0, contentRect.height > 0 else {
            contentLayer.contents = nil
            contentLayer.isHidden = true
            return
        }

        let rect = bitmap.rect
        let nx = CGFloat(rect.x) / CGFloat(output.renderWidth)
        let ny = CGFloat(rect.y) / CGFloat(output.renderHeight)
        let nw = CGFloat(rect.width) / CGFloat(output.renderWidth)
        let nh = CGFloat(rect.height) / CGFloat(output.renderHeight)

        let viewX = contentRect.minX + nx * contentRect.width
        let viewTop = contentRect.minY + ny * contentRect.height
        let viewW = nw * contentRect.width
        let viewH = nh * contentRect.height
        let layerY = container.isGeometryFlipped ? viewTop : bounds.height - viewTop - viewH

        contentLayer.contentsScale = max(container.contentsScale, 1.0)
        contentLayer.frame = CGRect(x: viewX, y: layerY, width: viewW, height: viewH)
        contentLayer.contents = bitmap.image
        contentLayer.isHidden = false
    }

    func clear() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        contentLayer.contents = nil
        contentLayer.isHidden = true
    }

    func detach() {
        clear()
        contentLayer.removeFromSuperlayer()
        container = nil
    }
}
