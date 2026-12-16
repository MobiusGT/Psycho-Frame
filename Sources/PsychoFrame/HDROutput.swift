import QuartzCore

/// How the open video reaches the display, as reported by ``PsychoFrameController/hdrOutputMode``.
public enum HDROutputMode: String, Sendable, Hashable, CaseIterable {
    /// No video is open, or its effective transfer (after any ``ColorOverride``) is SDR.
    /// ``PsychoFrameController/hdrOutputEnabled`` changes nothing in this state.
    case standardDynamicRange
    /// HDR10 (PQ) or HLG video shown with native EDR headroom on capable displays.
    case extendedDynamicRange
    /// HDR10 (PQ) or HLG video tone-mapped by Core Animation into SDR (peak pixel value 1.0).
    case toneMappedToSDR
}

/// Core Animation settings that ``PsychoFrameController`` applies to its video display layer.
///
/// HDR on uses `CALayer.DynamicRange.high` with automatic tone mapping, so HDR10 and HLG frames use
/// the display's EDR headroom. HDR off uses `.standard` with `toneMapMode = .ifSupported`, so Core
/// Animation tone-maps PQ and HLG frames into SDR instead of clipping them or showing flat PQ code
/// values. Decoded pixel buffers and their color attachments are not touched, so VideoToolbox
/// decoding, ``DecoderPolicy/forceSoftwareRaw`` and ``ColorOverride`` behave the same either way.
public struct HDROutputLayerPolicy: Sendable, Hashable {
    /// The ``PsychoFrameController/hdrOutputEnabled`` value this policy represents.
    public let hdrOutputEnabled: Bool

    /// Creates the layer policy for one HDR output setting.
    public init(hdrOutputEnabled: Bool) {
        self.hdrOutputEnabled = hdrOutputEnabled
    }

    /// `.high` with HDR output on, `.standard` with it off.
    public var preferredDynamicRange: CALayer.DynamicRange {
        hdrOutputEnabled ? .high : .standard
    }

    /// `.automatic` with HDR output on, `.ifSupported` with it off, so PQ and HLG always tone-map to SDR.
    public var toneMapMode: CALayer.ToneMapMode {
        hdrOutputEnabled ? .automatic : .ifSupported
    }

    /// Applies both settings to `layer` without implicit animation.
    @MainActor
    public func apply(to layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if layer.preferredDynamicRange != preferredDynamicRange {
            layer.preferredDynamicRange = preferredDynamicRange
        }
        if layer.toneMapMode != toneMapMode {
            layer.toneMapMode = toneMapMode
        }
    }
}

extension PsychoFrameController {
    /// How the open video currently reaches the display, given ``hdrOutputEnabled`` and the effective
    /// transfer after any ``colorOverride``.
    public var hdrOutputMode: HDROutputMode {
        guard mediaInfo?.videoStream != nil, effectiveVideoIsHDR else { return .standardDynamicRange }
        return hdrOutputEnabled ? .extendedDynamicRange : .toneMappedToSDR
    }

    /// Video that is HDR after `colorOverride` and is shown with EDR headroom. Subtitles dim toward
    /// `subtitleReferenceWhiteNits` only in this state; tone-mapped SDR output keeps them at SDR white.
    var displayedVideoIsHDR: Bool {
        effectiveVideoIsHDR && hdrOutputEnabled
    }

    var hdrOutputLayerPolicy: HDROutputLayerPolicy {
        HDROutputLayerPolicy(hdrOutputEnabled: hdrOutputEnabled)
    }

    func applyHDROutputPolicy() {
        let policy = hdrOutputLayerPolicy
        if let displayLayer { policy.apply(to: displayLayer) }
        if let sessionDisplayLayer, sessionDisplayLayer !== displayLayer { policy.apply(to: sessionDisplayLayer) }
    }
}
