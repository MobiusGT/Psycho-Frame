import Foundation

/// Licensing and dependency flavor used to compile the vendored FFmpeg stack.
public enum PsychoFrameBuildFlavor: String, Sendable, Hashable, CaseIterable {
    /// GPL-3.0 FFmpeg (`--enable-gpl --enable-version3` with `libdvdread` and `libdvdnav`).
    case gpl
    /// LGPL 2.1+ FFmpeg without GPL-only modules (such as `VIDEO_TS` catalog support).
    case lgpl
}

/// Opt-in bespoke capabilities exposed by Psycho Frame. All default to disabled (zero runtime cost).
public enum PsychoFrameCapability: String, Sendable, Hashable, CaseIterable {
    case gopRingBuffer
    case zeroCopyYCbCrFrameTap
    case rawInterlacedSoftwareDecode
    case inMemoryLibassHotReload
    case externalAudioSync
    case videoTSCatalog
    case pipelineTelemetry
    case exactPTSAudioPeaks
    case backgroundKeyframeThumbnailStrip
    case headlessLumaFrameChecksum

    /// True when this capability requires the GPL build flavor.
    public var requiresGPLFlavor: Bool {
        self == .videoTSCatalog
    }
}

/// Top-level configuration placeholder for Psycho Frame's opt-in modularity contract.
/// Detailed per-feature configuration options are added incrementally in M2+.
public struct PsychoFrameConfiguration: Sendable, Hashable {
    /// Capabilities explicitly opted into by the host application. Empty by default (zero cost).
    public var enabledCapabilities: Set<PsychoFrameCapability>

    public init(enabledCapabilities: Set<PsychoFrameCapability> = []) {
        self.enabledCapabilities = enabledCapabilities
    }

    /// Default configuration with every bespoke feature disabled.
    public static let `default` = PsychoFrameConfiguration()

    /// Returns whether `capability` is both requested and supported by the active build flavor.
    public func isEnabled(_ capability: PsychoFrameCapability) -> Bool {
        enabledCapabilities.contains(capability)
            && PsychoFrame.supportedCapabilities.contains(capability)
    }
}

/// Module namespace and build metadata for the Psycho Frame library.
public enum PsychoFrame {
    /// Library semantic version placeholder.
    public static let version: String = "0.1.0-dev"

    /// Upstream `sdusteric/reel` release tag from which this fork was bootstrapped.
    public static let upstreamReelBaseVersion: String = "0.1.5"

    /// Minimum supported macOS deployment version.
    public static let minimumMacOSVersion: String = "27.0"

    /// Active dependency licensing flavor selected at build time.
    public static var buildFlavor: PsychoFrameBuildFlavor {
        #if PSYCHOFRAME_LGPL
        .lgpl
        #else
        .gpl
        #endif
    }

    /// Capabilities supported by the active build flavor.
    public static var supportedCapabilities: Set<PsychoFrameCapability> {
        switch buildFlavor {
        case .gpl:
            Set(PsychoFrameCapability.allCases)
        case .lgpl:
            Set(PsychoFrameCapability.allCases.filter { !$0.requiresGPLFlavor })
        }
    }
}
