import CReelDeps

/// Signal space in which measurements were made.
public enum MeasurementDomain: String, Sendable, Hashable, Codable {
    /// Unconverted source samples.
    case rawYCbCr
    /// Normalized nonlinear RGB.
    case normalizedRGB
    /// Linear light RGB.
    case linearRGB
    /// SDR after tone mapping.
    case toneMappedSDR
}

/// Source of the inspected picture.
public struct ProcessingSource: Sendable, Hashable, Codable {
    /// Container stream identifier.
    public let streamID: String
    /// Source fingerprint or hashed URI.
    public let fingerprint: String
    /// Original picture identity.
    public let identity: FrameIdentity

    /// Creates a ProcessingSource value.
    public init(
        streamID: String,
        fingerprint: String,
        identity: FrameIdentity
    ) {
        self.streamID = streamID
        self.fingerprint = fingerprint
        self.identity = identity
    }
}

/// Observed decoder output.
public struct ProcessingDecode: Sendable, Hashable, Codable {
    /// Path actually used.
    public let path: ActiveDecodePath
    /// Decoded pixel format name.
    public let pixelFormat: String
    /// Valid bits per component.
    public let bitDepth: Int
    /// Whether grain was synthesized.
    public let av1FilmGrainApplied: Bool

    /// Creates a ProcessingDecode value.
    public init(
        path: ActiveDecodePath,
        pixelFormat: String,
        bitDepth: Int,
        av1FilmGrainApplied: Bool
    ) {
        self.path = path
        self.pixelFormat = pixelFormat
        self.bitDepth = bitDepth
        self.av1FilmGrainApplied = av1FilmGrainApplied
    }
}

/// Operations applied to the decoded picture.
public struct ProcessingSteps: Sendable, Hashable, Codable {
    /// Applied crop in source pixels.
    public let crop: VideoCropRect?
    /// Resized dimensions.
    public let resize: VideoSize?
    /// Resampling kernel.
    public let resizeKernel: String?
    /// Chroma upsampling method.
    public let chromaReconstruction: String?
    /// IVTC, deinterlacing and frame rate changes in order.
    public let temporalTransform: String?
    /// Tone mapping algorithm.
    public let toneMapping: String?
    /// Named numeric parameters of the selected algorithm.
    public let toneMappingParameters: [String: Double]

    /// Creates a ProcessingSteps value.
    public init(
        crop: VideoCropRect? = nil,
        resize: VideoSize? = nil,
        resizeKernel: String? = nil,
        chromaReconstruction: String? = nil,
        temporalTransform: String? = nil,
        toneMapping: String? = nil,
        toneMappingParameters: [String: Double] = [:]
    ) {
        self.crop = crop
        self.resize = resize
        self.resizeKernel = resizeKernel
        self.chromaReconstruction = chromaReconstruction
        self.temporalTransform = temporalTransform
        self.toneMapping = toneMapping
        self.toneMappingParameters = toneMappingParameters
    }
}

/// Observed storage formats and precision changes.
public struct ProcessingPrecision: Sendable, Hashable, Codable {
    /// Actual working format.
    public let intermediateFormat: String
    /// Final sample format.
    public let outputFormat: String
    /// Precision reductions or substitutions.
    public let fallbackNotices: [String]

    /// Creates a ProcessingPrecision value.
    public init(
        intermediateFormat: String,
        outputFormat: String,
        fallbackNotices: [String] = []
    ) {
        self.intermediateFormat = intermediateFormat
        self.outputFormat = outputFormat
        self.fallbackNotices = fallbackNotices
    }
}

/// Versions and renderer used for a result.
public struct ProcessingEnvironment: Sendable, Hashable, Codable {
    /// Library version.
    public let psychoFrameVersion: String
    /// Linked dependency flavor.
    public let buildFlavor: PsychoFrameBuildFlavor
    /// Linked FFmpeg version.
    public let ffmpegVersion: String
    /// Renderer name and version.
    public let renderer: String

    /// Creates a ProcessingEnvironment value.
    public init(
        psychoFrameVersion: String = PsychoFrame.version,
        buildFlavor: PsychoFrameBuildFlavor = PsychoFrame.buildFlavor,
        ffmpegVersion: String = String(cString: av_version_info()),
        renderer: String
    ) {
        self.psychoFrameVersion = psychoFrameVersion
        self.buildFlavor = buildFlavor
        self.ffmpegVersion = ffmpegVersion
        self.renderer = renderer
    }
}

/// Inspection outputs and diagnostics.
public struct ProcessingResult: Sendable, Hashable, Codable {
    /// Named digests over all active samples.
    public let allPlaneChecksums: [String: String]
    /// Nonfatal diagnostics.
    public let warnings: [String]
    /// Substitutions performed at runtime.
    public let fallbacks: [String]
    /// Signal domain of reported measurements.
    public let measurementDomain: MeasurementDomain?

    /// Creates a ProcessingResult value.
    public init(
        allPlaneChecksums: [String: String] = [:],
        warnings: [String] = [],
        fallbacks: [String] = [],
        measurementDomain: MeasurementDomain? = nil
    ) {
        self.allPlaneChecksums = allPlaneChecksums
        self.warnings = warnings
        self.fallbacks = fallbacks
        self.measurementDomain = measurementDomain
    }
}

/// Serializable record of how an inspection result was produced.
public struct ProcessingProvenance: Sendable, Hashable, Codable {
    /// Input identity and fingerprint.
    public let source: ProcessingSource
    /// Actual decode settings.
    public let decode: ProcessingDecode
    /// Original and effective color metadata.
    public let color: ColorMetadataProvenance
    /// Applied processing details.
    public let processing: ProcessingSteps
    /// Observed intermediate and output precision.
    public let precision: ProcessingPrecision
    /// Software and renderer versions.
    public let environment: ProcessingEnvironment
    /// Checksums and diagnostics.
    public let result: ProcessingResult

    /// Creates a ProcessingProvenance value.
    public init(
        source: ProcessingSource,
        decode: ProcessingDecode,
        color: ColorMetadataProvenance,
        processing: ProcessingSteps = .init(),
        precision: ProcessingPrecision,
        environment: ProcessingEnvironment,
        result: ProcessingResult = .init()
    ) {
        self.source = source
        self.decode = decode
        self.color = color
        self.processing = processing
        self.precision = precision
        self.environment = environment
        self.result = result
    }
}
