import CReelDeps
import Foundation

/// Licensing and dependency flavor used to compile the vendored FFmpeg stack.
public enum PsychoFrameBuildFlavor: String, Sendable, Hashable, Codable, CaseIterable {
    /// GPL-3.0 FFmpeg (`--enable-gpl --enable-version3` with `libdvdread` and `libdvdnav`).
    case gpl
    /// LGPL 2.1+ FFmpeg without GPL-only modules (such as `VIDEO_TS` catalog support).
    case lgpl
}

/// Opt-in bespoke capabilities exposed by Psycho Frame. All default to disabled (zero runtime cost).
public enum PsychoFrameCapability: String, Sendable, Hashable, Codable, CaseIterable {
    /// Demux-only packet and keyframe index built in the background after the first frame lands.
    /// Enables ``PsychoFrameController/packetIndex``, frame-exact lookup, and CFR or VFR detection.
    case packetIndex
    /// Memory-capped ring of decoded frames around the playhead for cached stepping and neighborhoods.
    case gopRingBuffer
    /// Zero-copy native YCbCr snapshots (``TappedVideoFrame``) through the same ring as `.gopRingBuffer`.
    case zeroCopyYCbCrFrameTap
    /// Field-preserving libavcodec decode with native YCbCr samples (same as ``DecoderPolicy/forceSoftwareRaw``).
    case rawInterlacedSoftwareDecode
    /// Two in-memory live ASS slots and custom font registration on a per-player `libass` instance.
    case inMemoryLibassHotReload
    /// Collects rendered subtitle bounds into ``PsychoFrameController/renderedSubtitleRects``.
    case subtitleBoundingRects
    /// A-B range playback with looping and pre-roll through ``PsychoFrameController/playRange(_:preRoll:loop:onComplete:)``.
    case boundedRangePlayback
    /// Short audio preview around each frame step, delivered as a ``FrameStepAudioBurst``.
    case frameStepAudioBurst
    /// Live source replacement that keeps the playhead, through ``PsychoFrameController/swapSource(to:preservingTime:)``.
    case sourceSwap
    /// Leader-driven clock sync for follower controllers, through ``PsychoFrameController/attachFollower(_:)``.
    case clockSync
    /// Still capture at any time without moving the clock, through ``PsychoFrameController/captureFrame(atMs:includeSubtitles:)``.
    case offClockFrameCapture
    /// Offset external soundtrack through ``PsychoFrameController/attachExternalAudio(_:)``.
    case externalAudioSync
    /// `VIDEO_TS` DVD title playback on the controller. Requires the GPL build flavor.
    case videoTSCatalog
    /// Blu-ray `BDMV` folder catalog, PlayItem playlist playback, and lossless playlist export
    /// from decrypted folders. Pure Swift parsing over the `mpegts` demuxer: both build flavors.
    case bdmvCatalog
    /// Live decode pipeline statistics in ``PsychoFrameController/activePipelineInfo`` and ``PsychoFrameController/diagnostics``.
    case pipelineTelemetry
    /// Detailed per-frame ``FrameMetadata`` and the ``PsychoFrameController/setFrameMetadataHandler(_:)`` callback.
    case frameTelemetry
    /// Background waveform peaks for the active audio track in ``PsychoFrameController/audioPeaks``.
    case exactPTSAudioPeaks
    /// Keyframe thumbnail strip from ``PsychoFrameController/generateThumbnailStrip(count:maxDimension:)``.
    case backgroundKeyframeThumbnailStrip
    /// Declares luma checksum intent only. Hashing runs when you call ``TappedVideoFrame/lumaChecksum()``.
    case headlessLumaFrameChecksum
    /// Concurrent Metal frame access from two sources.
    case dualSourceMetalTap
    /// Automatic alignment of comparison sources.
    case autoAlignment
    /// HDR still-image export.
    case hdrStillExport
    /// Waveform and other video scopes.
    case videoScopes
    /// Batch inspection of ASS subtitle events.
    case assBatchInspection
    /// Extraction of bitmap subtitle pictures.
    case bitmapSubtitleExtraction

    /// Shorthand alias for `.zeroCopyYCbCrFrameTap`.
    public static let frameTap: PsychoFrameCapability = .zeroCopyYCbCrFrameTap

    /// Request a complete rational packet index after the first frame lands.
    public static let exactPacketIndex: PsychoFrameCapability = .packetIndex

    /// Shorthand alias for `.exactPTSAudioPeaks`.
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

/// AV1 grain synthesis request for inspection decoders.
public enum AV1FilmGrainPolicy: String, Sendable, Hashable, Codable {
    /// Request synthesis when parameters are present.
    case apply
    /// Request the picture before synthesis.
    case bypass
    /// Leave the decoder default unchanged.
    case `default`
}

/// How the player decodes video.
public enum DecoderPolicy: Sendable, Hashable {
    /// VideoToolbox hardware decode when available, with automatic software fallback.
    case automatic
    /// Decode with libavcodec, preserving fields and native YCbCr samples.
    case forceSoftwareRaw
    /// Prefer hardware for motion and refine stopped Metal presentations with one native software decode.
    case hardwarePlayRawPause
}

/// Alternative spelling for the controller video decode policy.
public typealias DecodePolicy = DecoderPolicy

/// Time-pitch algorithm used for audio at rates other than 1.0.
public enum AudioTimePitchPolicy: String, Sendable, Hashable, CaseIterable {
    /// `AVAudioTimePitchAlgorithm.timeDomain`: pitch-preserved, low latency, suited to speech (default).
    case timeDomain
    /// `AVAudioTimePitchAlgorithm.spectral`: pitch-preserved, higher quality for music.
    case spectral
    /// `AVAudioTimePitchAlgorithm.varispeed`: pitch follows the rate, like tape.
    case varispeed
}

/// Audio behavior at playback rates below 1.0.
public enum SlowMotionAudioPolicy: Sendable, Hashable {
    /// Keeps audio at every rate, pitch-corrected by ``AudioTimePitchPolicy``.
    case pitchCorrected
    /// Mutes audio while the rate is below the associated threshold.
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
    /// Starts with no embedded subtitle track selected (default).
    case off
    /// Selects the track the container flags as default, if any.
    case respectDefaultFlags
    /// Selects only a track flagged as forced, if any.
    case forcedOnly
}

/// Settings copied into one embedded player. Either raw opt-in enables the same pipeline.
public struct PsychoFrameConfiguration: Sendable, Hashable {
    /// Default ``gopRingBufferMaxFrames`` (24 frames).
    public static let defaultGOPRingBufferMaxFrames = 24
    /// Default ``gopRingBufferMaxBytes`` (512 MiB).
    public static let defaultGOPRingBufferMaxBytes = 512 * 1024 * 1024
    /// Default BT.2408 SDR reference white luminance in nits for subtitles over HDR10/HLG video.
    public static let defaultSubtitleReferenceWhiteNits: Double = 203.0

    /// Requested opt-in capabilities. Check effective support with ``isEnabled(_:)``.
    public let enabledCapabilities: Set<PsychoFrameCapability>
    /// Video decode policy. Raw capability requests force ``DecoderPolicy/forceSoftwareRaw``.
    public let decoderPolicy: DecoderPolicy
    /// When `false`, the player decodes audio headlessly and never makes a sound.
    public let audioOutputEnabled: Bool
    /// Time-pitch algorithm for non-1.0 playback rates.
    public let audioTimePitchPolicy: AudioTimePitchPolicy
    /// Length of each ``FrameStepAudioBurst`` (default 60 ms).
    public let frameStepAudioBurstDuration: Duration
    /// Number of buckets in ``AudioWaveformPeaks`` (at least 1, default 1,024).
    public let audioPeakBucketCount: Int
    /// Audio behavior below 1.0x.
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
    /// Initial ``PsychoFrameController/hdrOutputEnabled`` value. Defaults to `true` (native EDR output
    /// for HDR10 and HLG); `false` starts the player tone-mapping HDR video into SDR.
    public let hdrOutputEnabled: Bool
    /// Initial embedded subtitle selection after open (default ``EmbeddedSubtitlePolicy/off``).
    public var embeddedSubtitlePolicy: EmbeddedSubtitlePolicy = .off
    /// Target SDR reference white luminance (in nits, default 203 nits / 1.0 EDR headroom) for
    /// subtitle overlays rendered over HDR10 (PQ) and HLG video.
    public let subtitleReferenceWhiteNits: Double
    /// Optional explicit path to a user-installed `libdvdcss` dynamic library for encrypted DVDs.
    /// Psycho Frame never bundles or downloads `libdvdcss`; when `nil`, standard macOS paths are checked.
    public let dvdCSSLibraryPath: URL?

    /// Optional shared inspection limits. No coordinator is allocated by default.
    public let resourceBudget: ResourceBudgetConfiguration?
    /// AV1 inspection decode policy, independent of playback.
    public let av1FilmGrainPolicy: AV1FilmGrainPolicy

    /// Creates a configuration. Out-of-range values are clamped, and a raw decode request through
    /// either `decoderPolicy` or `.rawInterlacedSoftwareDecode` enables both and forces deinterlacing off.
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
        hdrOutputEnabled: Bool = true,
        embeddedSubtitlePolicy: EmbeddedSubtitlePolicy = .off,
        subtitleReferenceWhiteNits: Double = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits,
        dvdCSSLibraryPath: URL? = nil,
        resourceBudget: ResourceBudgetConfiguration? = nil,
        av1FilmGrainPolicy: AV1FilmGrainPolicy = .default
    ) {
        let raw = decoderPolicy == .forceSoftwareRaw || enabledCapabilities.contains(.rawInterlacedSoftwareDecode)
        self.enabledCapabilities = raw ? enabledCapabilities.union([.rawInterlacedSoftwareDecode]) : enabledCapabilities
        self.decoderPolicy = raw ? .forceSoftwareRaw : decoderPolicy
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
        self.hdrOutputEnabled = hdrOutputEnabled
        self.embeddedSubtitlePolicy = embeddedSubtitlePolicy
        let fallbackNits = PsychoFrameConfiguration.defaultSubtitleReferenceWhiteNits
        self.subtitleReferenceWhiteNits = subtitleReferenceWhiteNits.isFinite
            ? min(400.0, max(80.0, subtitleReferenceWhiteNits))
            : fallbackNits
        self.dvdCSSLibraryPath = dvdCSSLibraryPath
        self.resourceBudget = resourceBudget
        self.av1FilmGrainPolicy = av1FilmGrainPolicy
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
    public static let version: String = "0.4.0-dev"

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
