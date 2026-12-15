import CReelDeps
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
    case packetIndex
    case gopRingBuffer
    case zeroCopyYCbCrFrameTap
    case rawInterlacedSoftwareDecode
    case inMemoryLibassHotReload
    case subtitleBoundingRects
    case boundedRangePlayback
    case frameStepAudioBurst
    case sourceSwap
    case clockSync
    case offClockFrameCapture
    case externalAudioSync
    case videoTSCatalog
    /// Blu-ray `BDMV` folder catalog, PlayItem playlist playback, and lossless playlist export
    /// from decrypted folders. Pure Swift parsing over the `mpegts` demuxer: both build flavors.
    case bdmvCatalog
    case pipelineTelemetry
    case frameTelemetry
    case exactPTSAudioPeaks
    case backgroundKeyframeThumbnailStrip
    case headlessLumaFrameChecksum

    /// Shorthand alias for `.zeroCopyYCbCrFrameTap`.
    public static let frameTap: PsychoFrameCapability = .zeroCopyYCbCrFrameTap

    /// Request a complete rational packet index after the first frame lands.
    public static let exactPacketIndex: PsychoFrameCapability = .packetIndex

    public static let audioPeakTap: PsychoFrameCapability = .exactPTSAudioPeaks

    /// Shorthand alias for `.inMemoryLibassHotReload`.
    public static let liveASSOverride: PsychoFrameCapability = .inMemoryLibassHotReload

    /// Shorthand alias for `.videoTSCatalog` (`VIDEO_TS` DVD cataloging, playback, and export).
    public static let videoTSDVD: PsychoFrameCapability = .videoTSCatalog

    /// Shorthand alias for `.bdmvCatalog` (Blu-ray `BDMV` cataloging, playback, and export).
    public static let bdmv: PsychoFrameCapability = .bdmvCatalog

    /// True when this capability requires the GPL build flavor.
    public var requiresGPLFlavor: Bool {
        self == .videoTSCatalog
    }
}

public enum DecoderPolicy: Sendable, Hashable {
    case automatic
    /// Decode with libavcodec, preserving fields and native YCbCr samples.
    case forceSoftwareRaw
}

public enum AudioTimePitchPolicy: String, Sendable, Hashable, CaseIterable {
    case timeDomain, spectral, varispeed
}

public enum SlowMotionAudioPolicy: Sendable, Hashable {
    case pitchCorrected
    case muteBelow(Double)

    func mutes(at rate: Double) -> Bool {
        if case .muteBelow(let threshold) = self { return rate < threshold }
        return false
    }
}

/// Controls whether Reel's GPU deinterlacer processes frames flagged as interlaced.
public enum DeinterlaceMode: String, Sendable, Hashable, CaseIterable {
    /// Leave raw interlaced fields intact (default for embedded Psycho Frame sessions).
    case off
    /// Automatically deinterlace interlaced frames via `ReelEngine.Deinterlacer`.
    case automatic
}

/// Initial selection only. Hosts can always select or hide a track after loading.
public enum EmbeddedSubtitlePolicy: Sendable, Hashable {
    case off
    case respectDefaultFlags
    case forcedOnly
}

/// Settings copied into one embedded player. Either raw opt-in enables the same pipeline.
public struct PsychoFrameConfiguration: Sendable, Hashable {
    public static let defaultGOPRingBufferMaxFrames = 24
    public static let defaultGOPRingBufferMaxBytes = 512 * 1024 * 1024
    /// Default BT.2408 SDR reference white luminance in nits for subtitles over HDR10/HLG video.
    public static let defaultSubtitleReferenceWhiteNits: Double = 203.0

    public let enabledCapabilities: Set<PsychoFrameCapability>
    public let decoderPolicy: DecoderPolicy
    public let audioOutputEnabled: Bool
    public let audioTimePitchPolicy: AudioTimePitchPolicy
    public let frameStepAudioBurstDuration: Duration
    public let audioPeakBucketCount: Int
    public let slowMotionAudioPolicy: SlowMotionAudioPolicy
    /// Default false: embedded players never register Now Playing metadata or hijack hardware media keys.
    public let integratesWithSystemMediaControls: Bool
    /// Default false: embedded players never enable or advertise Picture-in-Picture.
    public let allowsPictureInPicture: Bool
    /// Maximum decoded frames retained in the opt-in GOP ring buffer while paused.
    public let gopRingBufferMaxFrames: Int
    /// Maximum real pixel-buffer bytes retained in the opt-in GOP ring buffer while paused.
    public let gopRingBufferMaxBytes: Int
    /// Initial viewport display crop, aspect, and scaling filter policy.
    public let viewportDisplayPolicy: ViewportDisplayPolicy
    /// Initial deinterlace mode (defaults to `.off`; `.forceSoftwareRaw` always enforces `.off`).
    public let deinterlaceMode: DeinterlaceMode
    public var embeddedSubtitlePolicy: EmbeddedSubtitlePolicy = .off
    /// Target SDR reference white luminance (in nits, default 203 nits / 1.0 EDR headroom) for
    /// subtitle overlays rendered over HDR10 (PQ) and HLG video.
    public let subtitleReferenceWhiteNits: Double
    /// Optional explicit path to a user-installed `libdvdcss` dynamic library for encrypted DVDs.
    /// Psycho Frame never bundles or downloads `libdvdcss`; when `nil`, standard macOS paths are checked.
    public let dvdCSSLibraryPath: URL?

    public init(
        enabledCapabilities: Set<PsychoFrameCapability> = [],
        decoderPolicy: DecoderPolicy = .automatic,
        audioOutputEnabled: Bool = true,
        slowMotionAudioPolicy: SlowMotionAudioPolicy = .pitchCorrected,
        audioTimePitchPolicy: AudioTimePitchPolicy = .timeDomain,
        frameStepAudioBurstDuration: Duration = .milliseconds(60),
        audioPeakBucketCount: Int = 1_024,
        integratesWithSystemMediaControls: Bool = false,
        allowsPictureInPicture: Bool = false,
        gopRingBufferMaxFrames: Int = PsychoFrameConfiguration.defaultGOPRingBufferMaxFrames,
        gopRingBufferMaxBytes: Int = PsychoFrameConfiguration.defaultGOPRingBufferMaxBytes,
        viewportDisplayPolicy: ViewportDisplayPolicy = .default,
        deinterlaceMode: DeinterlaceMode = .off,
        embeddedSubtitlePolicy: EmbeddedSubtitlePolicy = .off,
        subtitleReferenceWhiteNits: Double = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits,
        dvdCSSLibraryPath: URL? = nil
    ) {
        let raw = decoderPolicy == .forceSoftwareRaw || enabledCapabilities.contains(.rawInterlacedSoftwareDecode)
        self.enabledCapabilities = raw ? enabledCapabilities.union([.rawInterlacedSoftwareDecode]) : enabledCapabilities
        self.decoderPolicy = raw ? .forceSoftwareRaw : .automatic
        self.audioOutputEnabled = audioOutputEnabled
        self.audioTimePitchPolicy = audioTimePitchPolicy
        self.frameStepAudioBurstDuration = frameStepAudioBurstDuration
        self.audioPeakBucketCount = max(1, audioPeakBucketCount)
        self.slowMotionAudioPolicy = slowMotionAudioPolicy
        self.integratesWithSystemMediaControls = integratesWithSystemMediaControls
        self.allowsPictureInPicture = allowsPictureInPicture
        // Both software decode pools add 12 buffers of headroom to the frame cap.
        self.gopRingBufferMaxFrames = min(Int.max - 12, max(1, gopRingBufferMaxFrames))
        self.gopRingBufferMaxBytes = max(0, gopRingBufferMaxBytes)
        self.viewportDisplayPolicy = viewportDisplayPolicy
        self.deinterlaceMode = raw ? .off : deinterlaceMode
        self.embeddedSubtitlePolicy = embeddedSubtitlePolicy
        let fallbackNits = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits
        self.subtitleReferenceWhiteNits = subtitleReferenceWhiteNits.isFinite
            ? min(400.0, max(80.0, subtitleReferenceWhiteNits))
            : fallbackNits
        self.dvdCSSLibraryPath = dvdCSSLibraryPath
    }

    /// Default configuration with every bespoke feature disabled and system media controls isolated.
    public static let `default` = PsychoFrameConfiguration()

    /// Returns whether `capability` is both requested and supported by the active build flavor.
    public func isEnabled(_ capability: PsychoFrameCapability) -> Bool {
        enabledCapabilities.contains(capability)
            && PsychoFrame.supportedCapabilities.contains(capability)
    }

    /// True when either `.gopRingBuffer` or `.zeroCopyYCbCrFrameTap` (`.frameTap`) is enabled.
    var ringBufferEnabled: Bool {
        isEnabled(.gopRingBuffer) || isEnabled(.zeroCopyYCbCrFrameTap)
    }
}

/// Module namespace and build metadata for the Psycho Frame library.
public enum PsychoFrame {
    /// Library semantic version placeholder.
    public static let version: String = "0.2.0-dev"

    /// Upstream `sdusteric/reel` release tag from which this fork was bootstrapped.
    public static let upstreamReelBaseVersion: String = "0.1.5"

    /// Minimum supported macOS deployment version.
    public static let minimumMacOSVersion: String = "27.0"

    /// License flavor compiled into the linked dependency archive.
    public static var buildFlavor: PsychoFrameBuildFlavor {
        psychoframe_deps_is_gpl() == 1 ? .gpl : .lgpl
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
