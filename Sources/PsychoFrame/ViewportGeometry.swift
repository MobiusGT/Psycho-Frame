import CoreGraphics
import Foundation
import ReelCore
import ReelEngine

/// Controls whether container-declared Matroska `PixelCrop*` insets are applied during display.
public enum CropMode: String, Sendable, Hashable, CaseIterable {
    /// Honors Matroska `PixelCrop*` (clean aperture) without breaking VideoToolbox decoding.
    case mkvPixelCrop
    /// Displays the full uncropped coded pixel grid for restoration and QA inspection.
    case rawCoded

    /// Semantic alias for `.mkvPixelCrop`.
    public static let containerCrop: CropMode = .mkvPixelCrop
}

/// Controls whether sample/display aspect ratio scaling is applied during display.
public enum AspectMode: String, Sendable, Hashable, CaseIterable {
    /// Scales coded pixels by SAR/DAR for square-pixel presentation.
    case displayDAR
    /// Displays unscaled 1:1 storage pixels, ignoring SAR/DAR.
    case storagePAR
}

/// Texture sampling filter applied to `AVSampleBufferDisplayLayer`.
public enum ScalingFilter: String, Sendable, Hashable, CaseIterable {
    /// Bilinear filtering for normal viewing.
    case linear
    /// Nearest-neighbor sampling for pixel inspection at high zoom.
    case nearest
}

/// Runtime-toggleable display geometry and filtering policy.
public struct ViewportDisplayPolicy: Sendable, Hashable {
    /// Which crop to apply before fitting.
    public var cropMode: CropMode
    /// Display aspect or 1:1 storage pixels.
    public var aspectMode: AspectMode
    /// Texture filter for scaling.
    public var scalingFilter: ScalingFilter

    /// Creates a policy. Defaults to container crop, display aspect and linear scaling.
    public init(
        cropMode: CropMode = .mkvPixelCrop,
        aspectMode: AspectMode = .displayDAR,
        scalingFilter: ScalingFilter = .linear
    ) {
        self.cropMode = cropMode
        self.aspectMode = aspectMode
        self.scalingFilter = scalingFilter
    }

    /// Container crop, display aspect and linear scaling.
    public static let `default` = ViewportDisplayPolicy()
}

/// Unified zoom and pan state for a video viewport, clamped cleanly against content overflow.
public struct ViewportTransform: Sendable, Hashable {
    /// Smallest zoom factor (fit).
    public static let minZoom: Double = 1.0
    /// Largest zoom factor.
    public static let maxZoom: Double = 32.0

    /// Zoom factor on top of the fitted picture, clamped to ``minZoom`` through ``maxZoom``.
    public var zoom: Double {
        didSet { zoom = Self.clampZoom(zoom) }
    }

    /// Offset of the zoomed picture from center, in container points. Non-finite values become 0.
    public var pan: CGPoint {
        didSet { pan = Self.sanitizePan(pan) }
    }

    /// Creates a transform with clamped zoom.
    public init(zoom: Double = 1.0, pan: CGPoint = .zero) {
        self.zoom = Self.clampZoom(zoom)
        self.pan = Self.sanitizePan(pan)
    }

    /// No zoom and no pan.
    public static let identity = ViewportTransform()

    /// Clamps `pan` so zoomed content cannot drift outside the container edges.
    /// At `zoom == 1.0`, pan always clamps to `.zero`.
    public func clamped(baseContentRect: CGRect, containerSize: CGSize) -> ViewportTransform {
        let z = Self.clampZoom(zoom)
        guard baseContentRect.width > 0, baseContentRect.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return ViewportTransform(zoom: z, pan: .zero)
        }
        let scaledW = baseContentRect.width * z
        let scaledH = baseContentRect.height * z
        let maxPanX = max(0, (scaledW - containerSize.width) / 2.0)
        let maxPanY = max(0, (scaledH - containerSize.height) / 2.0)
        let clampedX = min(maxPanX, max(-maxPanX, pan.x))
        let clampedY = min(maxPanY, max(-maxPanY, pan.y))
        return ViewportTransform(zoom: z, pan: CGPoint(x: clampedX, y: clampedY))
    }

    private static func clampZoom(_ value: Double) -> Double {
        value.isFinite ? min(maxZoom, max(minZoom, value)) : 1.0
    }

    private static func sanitizePan(_ value: CGPoint) -> CGPoint {
        CGPoint(x: value.x.isFinite ? value.x : 0, y: value.y.isFinite ? value.y : 0)
    }
}

/// Immutable source-video grid parameters used by `ViewportGeometry`.
public struct VideoGeometry: Sendable, Hashable {
    /// Coded frame size in pixels.
    public let codedSize: VideoSize
    /// Container crop insets.
    public let pixelCrop: PixelCrop
    /// Sample (pixel) aspect ratio.
    public let sampleAspectRatio: Rational
    /// Display rotation in degrees: 0, 90, 180 or 270.
    public let rotation: Int

    /// Creates video geometry. Rotations other than 0, 90, 180 and 270 become 0, and an invalid aspect becomes 1:1.
    public init(
        codedSize: VideoSize,
        pixelCrop: PixelCrop = .zero,
        sampleAspectRatio: Rational = Rational(1, 1),
        rotation: Int = 0
    ) {
        self.codedSize = codedSize
        self.pixelCrop = pixelCrop
        self.sampleAspectRatio = sampleAspectRatio.isValid ? sampleAspectRatio : Rational(1, 1)
        let normalized = ((rotation % 360) + 360) % 360
        self.rotation = [0, 90, 180, 270].contains(normalized) ? normalized : 0
    }
}

/// Pure, side-effect-free viewport layout and bidirectional coordinate mapping math.
public struct ViewportGeometry: Sendable, Hashable {
    /// The source video grid.
    public let video: VideoGeometry
    /// Crop, aspect and scaling policy.
    public let policy: ViewportDisplayPolicy
    /// Zoom and pan.
    public let transform: ViewportTransform

    /// Creates viewport geometry.
    public init(
        video: VideoGeometry,
        policy: ViewportDisplayPolicy = .default,
        transform: ViewportTransform = .identity
    ) {
        self.video = video
        self.policy = policy
        self.transform = transform
    }

    /// Active rectangle in coded video pixel coordinates (top-left origin).
    public var activePixelRect: CGRect {
        let codedW = max(1, video.codedSize.width)
        let codedH = max(1, video.codedSize.height)
        switch policy.cropMode {
        case .rawCoded:
            return CGRect(x: 0, y: 0, width: codedW, height: codedH)
        case .mkvPixelCrop:
            let left = max(0, min(video.pixelCrop.left, codedW - 1))
            let right = max(0, min(video.pixelCrop.right, codedW - 1 - left))
            let top = max(0, min(video.pixelCrop.top, codedH - 1))
            let bottom = max(0, min(video.pixelCrop.bottom, codedH - 1 - top))
            return CGRect(x: left, y: top, width: codedW - left - right, height: codedH - top - bottom)
        }
    }

    /// Aspect-adjusted presentation dimensions before fitting into a container.
    public var presentationSize: CGSize {
        let active = activePixelRect
        var width = active.width
        let height = active.height
        if policy.aspectMode == .displayDAR, video.sampleAspectRatio.isValid {
            width *= Double(video.sampleAspectRatio.num) / Double(video.sampleAspectRatio.den)
        }
        if video.rotation == 90 || video.rotation == 270 {
            return CGSize(width: height, height: width)
        }
        return CGSize(width: width, height: height)
    }

    /// Unzoomed aspect-fitted video rect centered inside `containerSize` (top-left origin).
    public func baseContentRect(in containerSize: CGSize) -> CGRect {
        let size = presentationSize
        guard containerSize.width > 0, containerSize.height > 0, size.width > 0, size.height > 0 else {
            return .zero
        }
        let scale = min(containerSize.width / size.width, containerSize.height / size.height)
        let fittedW = size.width * scale
        let fittedH = size.height * scale
        return CGRect(
            x: (containerSize.width - fittedW) / 2.0,
            y: (containerSize.height - fittedH) / 2.0,
            width: fittedW,
            height: fittedH
        )
    }

    /// Clamped transform for `containerSize`.
    public func clampedTransform(in containerSize: CGSize) -> ViewportTransform {
        transform.clamped(baseContentRect: baseContentRect(in: containerSize), containerSize: containerSize)
    }

    /// Exact post-crop, SAR-aware, zoom/pan-adjusted video rect inside `containerSize` (top-left origin).
    public func videoContentRect(in containerSize: CGSize) -> CGRect {
        let base = baseContentRect(in: containerSize)
        guard base.width > 0, base.height > 0 else { return .zero }
        let clamped = transform.clamped(baseContentRect: base, containerSize: containerSize)
        let scaledW = base.width * clamped.zoom
        let scaledH = base.height * clamped.zoom
        return CGRect(
            x: (containerSize.width - scaledW) / 2.0 + clamped.pan.x,
            y: (containerSize.height - scaledH) / 2.0 + clamped.pan.y,
            width: scaledW,
            height: scaledH
        )
    }

    /// Maps a point in container view coordinates (top-left origin) to coded video pixel coordinates.
    /// Returns `nil` when `point` falls outside the displayed video rect (letterbox/pillarbox margin).
    public func viewPointToVideoPixel(_ point: CGPoint, containerSize: CGSize) -> CGPoint? {
        let rect = videoContentRect(in: containerSize)
        guard rect.width > 0, rect.height > 0,
              point.x >= rect.minX, point.x <= rect.maxX,
              point.y >= rect.minY, point.y <= rect.maxY else {
            return nil
        }
        let nx = (point.x - rect.minX) / rect.width
        let ny = (point.y - rect.minY) / rect.height
        let (rx, ry): (Double, Double) = switch video.rotation {
        case 90: (ny, 1.0 - nx)
        case 180: (1.0 - nx, 1.0 - ny)
        case 270: (1.0 - ny, nx)
        default: (nx, ny)
        }
        let active = activePixelRect
        return CGPoint(x: active.minX + rx * active.width, y: active.minY + ry * active.height)
    }

    /// Maps coded video pixel coordinates (top-left origin) to container view coordinates.
    /// Returns `nil` when `pixel` lies outside the active (uncropped) pixel region.
    public func videoPixelToViewPoint(_ pixel: CGPoint, containerSize: CGSize) -> CGPoint? {
        let rect = videoContentRect(in: containerSize)
        let active = activePixelRect
        guard rect.width > 0, rect.height > 0, active.width > 0, active.height > 0,
              pixel.x >= active.minX, pixel.x <= active.maxX,
              pixel.y >= active.minY, pixel.y <= active.maxY else {
            return nil
        }
        let rx = (pixel.x - active.minX) / active.width
        let ry = (pixel.y - active.minY) / active.height
        let (nx, ny): (Double, Double) = switch video.rotation {
        case 90: (1.0 - ry, rx)
        case 180: (1.0 - rx, 1.0 - ry)
        case 270: (ry, 1.0 - rx)
        default: (rx, ry)
        }
        return CGPoint(x: rect.minX + nx * rect.width, y: rect.minY + ny * rect.height)
    }

    /// Maps a container view point directly into ASS `PlayResX x PlayResY` subtitle script coordinates.
    /// Returns `nil` when `point` falls outside the displayed video rect or `playRes` is non-positive.
    public func viewPointToPlayRes(_ point: CGPoint, containerSize: CGSize, playRes: CGSize) -> CGPoint? {
        guard playRes.width > 0, playRes.height > 0 else { return nil }
        let rect = videoContentRect(in: containerSize)
        guard rect.width > 0, rect.height > 0,
              point.x >= rect.minX, point.x <= rect.maxX,
              point.y >= rect.minY, point.y <= rect.maxY else {
            return nil
        }
        let nx = (point.x - rect.minX) / rect.width
        let ny = (point.y - rect.minY) / rect.height
        return CGPoint(x: nx * playRes.width, y: ny * playRes.height)
    }

    /// Builds clean-aperture and pixel-aspect overrides for `VideoOutput` so `AVSampleBufferDisplayLayer`
    /// honors `cropMode` and `aspectMode` without breaking VideoToolbox decoding.
    func displayGeometryOverrides() -> (removeCleanAperture: Bool, cleanAperture: VideoOutput.DisplayOverrides.CleanAperture?, aspectRatio: VideoOutput.DisplayOverrides.AspectRatio?) {
        let codedW = max(1, video.codedSize.width)
        let codedH = max(1, video.codedSize.height)
        let removeCleanAperture: Bool
        let cleanAperture: VideoOutput.DisplayOverrides.CleanAperture?
        switch policy.cropMode {
        case .rawCoded:
            removeCleanAperture = true
            cleanAperture = nil
        case .mkvPixelCrop:
            removeCleanAperture = false
            if video.pixelCrop != .zero {
                let active = activePixelRect
                let left = Double(active.minX)
                let right = Double(codedW) - Double(active.maxX)
                let top = Double(active.minY)
                let bottom = Double(codedH) - Double(active.maxY)
                cleanAperture = VideoOutput.DisplayOverrides.CleanAperture(
                    width: Int(active.width),
                    height: Int(active.height),
                    horizontalOffset: (left - right) / 2.0,
                    verticalOffset: (top - bottom) / 2.0
                )
            } else {
                cleanAperture = nil
            }
        }
        let aspectRatio: VideoOutput.DisplayOverrides.AspectRatio?
        switch policy.aspectMode {
        case .storagePAR:
            aspectRatio = VideoOutput.DisplayOverrides.AspectRatio(horizontal: 1, vertical: 1)
        case .displayDAR:
            if video.sampleAspectRatio.num != video.sampleAspectRatio.den {
                aspectRatio = VideoOutput.DisplayOverrides.AspectRatio(
                    horizontal: Int(video.sampleAspectRatio.num),
                    vertical: Int(video.sampleAspectRatio.den)
                )
            } else if video.pixelCrop != .zero {
                aspectRatio = VideoOutput.DisplayOverrides.AspectRatio(horizontal: 1, vertical: 1)
            } else {
                aspectRatio = nil
            }
        }
        return (removeCleanAperture, cleanAperture, aspectRatio)
    }
}
