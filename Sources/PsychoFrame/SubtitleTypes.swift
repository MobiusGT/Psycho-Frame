import CoreGraphics
import CReelDeps
import Foundation
import QuartzCore
import ReelEngine

/// Resident in-memory `libass` script slot for instant zero-reparse A/B subtitle swapping.
public enum LiveASSSlot: String, Sendable, Hashable, CaseIterable {
    case primary
    case secondary
}

/// Custom font payload registered directly into a controller's isolated `ASS_Library`.
public enum FontSource: Sendable, Hashable {
    case fileURL(URL)
    case data(name: String, data: Data)
}

/// Errors thrown by the isolated per-instance subtitle engine.
public enum SubtitleError: Error, Sendable, Hashable, LocalizedError {
    case libraryUnavailable
    case rendererUnavailable
    case parseFailed(String)
    case emptyFontData(String)
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .libraryUnavailable:
            return "Failed to initialize per-instance libass library."
        case .rendererUnavailable:
            return "Failed to initialize per-instance libass renderer."
        case .parseFailed(let detail):
            return "Failed to parse ASS subtitle script: \(detail)"
        case .emptyFontData(let name):
            return "Font source '\(name)' contains no bytes."
        case .unsupportedFormat(let format):
            return "Unsupported subtitle format '\(format)'."
        }
    }
}

/// Screen-aligned bounding rectangle of a rendered subtitle region derived from `libass` `ASS_Image`
/// placement (or bitmap subtitle rects) for the active frame.
public struct RenderedSubtitleRect: Sendable, Hashable {
    /// Bounding rectangle in active video pixel coordinates (top-left origin),
    /// matching the active `ViewportDisplayPolicy` (post-crop DAR or raw coded PAR).
    public let videoRect: CGRect
    /// Normalized bounding rectangle in `[0, 1]` active video coordinates (top-left origin).
    public let normalizedRect: CGRect

    public init(videoRect: CGRect, normalizedRect: CGRect) {
        self.videoRect = videoRect
        self.normalizedRect = normalizedRect
    }

    /// Maps this subtitle bounding rectangle into container view coordinates (top-left origin)
    /// using `ViewportGeometry`, honoring crop, aspect ratio, zoom, and pan.
    public func viewRect(in containerSize: CGSize, using geometry: ViewportGeometry) -> CGRect {
        let content = geometry.videoContentRect(in: containerSize)
        guard content.width > 0, content.height > 0 else { return .zero }
        return CGRect(
            x: content.minX + normalizedRect.minX * content.width,
            y: content.minY + normalizedRect.minY * content.height,
            width: normalizedRect.width * content.width,
            height: normalizedRect.height * content.height
        )
    }
}

/// Independent visibility toggles for embedded container tracks and live in-memory ASS overrides.
public struct SubtitleVisibility: Sendable, Hashable {
    public var embedded: Bool
    public var liveOverride: Bool

    public init(embedded: Bool = true, liveOverride: Bool = true) {
        self.embedded = embedded
        self.liveOverride = liveOverride
    }
}

/// Canonical `YCbCr Matrix` header parsed from an `ASS_Track`.
public enum ASSYCbCrMatrixHeader: String, Sendable, Hashable, CaseIterable {
    case `default` = "Default"
    case unknown = "Unknown"
    case none = "None"
    case bt601TV = "TV.601"
    case bt601PC = "PC.601"
    case bt709TV = "TV.709"
    case bt709PC = "PC.709"
    case smpte240mTV = "TV.240M"
    case smpte240mPC = "PC.240M"
    case fccTV = "TV.FCC"
    case fccPC = "PC.FCC"

    init(_ raw: ASS_YCbCrMatrix) {
        switch raw {
        case YCBCR_DEFAULT: self = .default
        case YCBCR_UNKNOWN: self = .unknown
        case YCBCR_NONE: self = .none
        case YCBCR_BT601_TV: self = .bt601TV
        case YCBCR_BT601_PC: self = .bt601PC
        case YCBCR_BT709_TV: self = .bt709TV
        case YCBCR_BT709_PC: self = .bt709PC
        case YCBCR_SMPTE240M_TV: self = .smpte240mTV
        case YCBCR_SMPTE240M_PC: self = .smpte240mPC
        case YCBCR_FCC_TV: self = .fccTV
        case YCBCR_FCC_PC: self = .fccPC
        default: self = .unknown
        }
    }
}

/// SDR-over-HDR reference-white anchoring policy for subtitle layers and off-clock compositing.
///
/// Subtitles always render in standard 8-bit `sRGB` anchored to SDR reference white
/// (`preferredDynamicRange = .standard`, `contentsHeadroom = 1.0`, BT.2408 ~203 nits), keeping
/// `#FFFFFF` dialogue comfortable over HDR10 (PQ) and HLG video instead of hitting peak EDR nits.
public struct SubtitleDynamicRangePolicy: Sendable, Hashable {
    /// BT.2408 standard SDR reference white in HDR, matching `HDRToneMapper.referenceWhiteNits`.
    public static let bt2408ReferenceWhiteNits: Double = HDRToneMapper.referenceWhiteNits

    public let referenceWhiteNits: Double
    public let isVideoHDR: Bool

    public init(referenceWhiteNits: Double = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits, isVideoHDR: Bool = false) {
        self.referenceWhiteNits = referenceWhiteNits.isFinite ? min(400.0, max(80.0, referenceWhiteNits)) : Self.bt2408ReferenceWhiteNits
        self.isVideoHDR = isVideoHDR
    }

    /// Subtitle textures and off-clock composites always use standard 8-bit sRGB (never extended HDR).
    public var targetColorSpaceName: CFString { CGColorSpace.sRGB }

    /// Core Animation dynamic range enforced on subtitle overlay layers (strictly SDR standard).
    public var preferredLayerDynamicRange: CALayer.DynamicRange { .standard }

    /// Core Animation EDR headroom enforced on subtitle overlay layers (1.0 = SDR reference white).
    public var layerContentsHeadroom: CGFloat { 1.0 }

    /// Linear luminance factor applied to subtitle RGB over HDR video when `referenceWhiteNits` is
    /// configured below BT.2408 reference white (203 nits). Capped at `1.0` so subtitles never exceed
    /// SDR reference white.
    public var linearLuminanceScale: Double {
        guard isVideoHDR else { return 1.0 }
        return min(1.0, max(0.2, referenceWhiteNits / Self.bt2408ReferenceWhiteNits))
    }

    /// sRGB channel multiplier corresponding to `linearLuminanceScale`.
    public var sRGBChannelScale: Double {
        let linear = linearLuminanceScale
        guard linear < 0.999 else { return 1.0 }
        // IEC 61966-2-1 sRGB OETF so lowered nits map accurately in 8-bit sRGB space.
        if linear <= 0.003_130_8 {
            return 12.92 * linear
        }
        return 1.055 * pow(linear, 1.0 / 2.4) - 0.055
    }

    /// Applies SDR reference-white isolation directly to a subtitle overlay `CALayer`.
    @MainActor
    public func apply(to layer: CALayer) {
        layer.preferredDynamicRange = preferredLayerDynamicRange
        layer.contentsHeadroom = layerContentsHeadroom
    }
}

/// Active `libass` storage/frame geometry derived purely from `ViewportGeometry`.
public struct SubtitleRenderGeometry: Sendable, Hashable {
    /// Maximum render raster dimension on one axis to keep extreme 32x zoom bounded in memory.
    public static let maxRasterDimension = 4_096

    /// Active video coordinate space matching `ViewportDisplayPolicy`
    /// (post-crop DAR in `.mkvPixelCrop` + `.displayDAR`, coded pixels in `.rawCoded` + `.storagePAR`).
    public let storageSize: VideoSize
    /// Rasterization canvas in pixels, aspect-matched to `storageSize`.
    public let renderSize: VideoSize
    /// Content rect inside the container (points, top-left origin), or `(0, 0, storageW, storageH)` when headless.
    public let videoContentRect: CGRect

    public init(storageSize: VideoSize, renderSize: VideoSize, videoContentRect: CGRect) {
        self.storageSize = storageSize
        self.renderSize = renderSize
        self.videoContentRect = videoContentRect
    }

    /// Resolves aligned `libass` storage and raster dimensions for `geometry`.
    public static func resolve(
        geometry: ViewportGeometry,
        containerSize: CGSize? = nil,
        backingScale: CGFloat = 1.0
    ) -> SubtitleRenderGeometry {
        let presentation = geometry.presentationSize
        let storageW = max(1, Int(presentation.width.rounded()))
        let storageH = max(1, Int(presentation.height.rounded()))
        let storage = VideoSize(width: storageW, height: storageH)

        guard let containerSize, containerSize.width > 0, containerSize.height > 0 else {
            return SubtitleRenderGeometry(
                storageSize: storage,
                renderSize: storage,
                videoContentRect: CGRect(x: 0, y: 0, width: storageW, height: storageH)
            )
        }

        let contentRect = geometry.videoContentRect(in: containerSize)
        guard contentRect.width > 0, contentRect.height > 0 else {
            return SubtitleRenderGeometry(
                storageSize: storage,
                renderSize: storage,
                videoContentRect: .zero
            )
        }

        let scale = max(1.0, backingScale.isFinite ? Double(backingScale) : 1.0)
        var targetW = max(1.0, contentRect.width * scale)
        var targetH = max(1.0, contentRect.height * scale)
        let cap = Double(max(Self.maxRasterDimension, max(storageW, storageH)))
        let largest = max(targetW, targetH)
        if largest > cap {
            let down = cap / largest
            targetW *= down
            targetH *= down
        }
        return SubtitleRenderGeometry(
            storageSize: storage,
            renderSize: VideoSize(width: max(1, Int(targetW.rounded())), height: max(1, Int(targetH.rounded()))),
            videoContentRect: contentRect
        )
    }

    /// Exact video-space render geometry for an off-clock captured `CGImage`.
    public static func exactFrame(width: Int, height: Int) -> SubtitleRenderGeometry {
        let w = max(1, width)
        let h = max(1, height)
        let size = VideoSize(width: w, height: h)
        return SubtitleRenderGeometry(
            storageSize: size,
            renderSize: size,
            videoContentRect: CGRect(x: 0, y: 0, width: w, height: h)
        )
    }
}

/// Diagnostics snapshot reported by one controller's isolated `libass` instance.
public struct SubtitleEngineDiagnostics: Sendable, Hashable {
    public let missingGlyphs: Int
    public let selectedFonts: [String]
    public let fallbackFamilies: [String]
    public let liveParseCount: Int
    public let activeSlot: LiveASSSlot
    public let activeYCbCrMatrix: ASSYCbCrMatrixHeader?
    public let embeddedFontCount: Int
    public let registeredFontCount: Int
}

extension ViewportGeometry {
    /// Maps a `RenderedSubtitleRect` into container view coordinates (top-left origin).
    public func viewRect(for subtitleRect: RenderedSubtitleRect, in containerSize: CGSize) -> CGRect {
        subtitleRect.viewRect(in: containerSize, using: self)
    }
}
