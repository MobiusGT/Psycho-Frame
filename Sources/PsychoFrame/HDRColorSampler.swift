import Foundation
import simd

/// Side length of the sampling window in source pixels.
public enum ColorSampleRadius: Int, Sendable, Hashable, Codable {
    /// One pixel.
    case point1x1 = 1
    /// Up to nine pixels.
    case average3x3 = 3
    /// Up to twenty-five pixels.
    case average5x5 = 5
}

/// Stage at which a region is averaged for the SDR reference.
public enum ColorSamplingSpace: String, Sendable, Hashable, Codable {
    /// Average before gamut conversion and tone mapping.
    case sourceEncoded
    /// Render each pixel to reference SDR before averaging.
    case renderedOutput
}

/// Domain used to combine pixels.
public enum ColorAveragingMode: String, Sendable, Hashable, Codable {
    /// Average radiometric intensities.
    case linearLight
    /// Average nonlinear component values.
    case encodedValues
}

/// Controls color inspection without altering playback.
public struct ColorSampleOptions: Sendable, Hashable, Codable {
    /// Source pixel window.
    public var radius: ColorSampleRadius
    /// Processing stage used for the reference color.
    public var samplingSpace: ColorSamplingSpace
    /// Averaging domain.
    public var averagingMode: ColorAveragingMode
    /// Reference SDR white in cd/m².
    public var targetPeakNits: Double
    /// HLG reference display.
    public var hlgAssumptions: HLGDisplayAssumptions
    /// Corrections to decoded color tags.
    public var colorOverride: ColorOverride?
    /// Interpret the point in oriented display coordinates.
    public var applyDisplayTransform: Bool

    /// Creates an inspection request for a point or bounded region.
    public init(radius: ColorSampleRadius = .point1x1, samplingSpace: ColorSamplingSpace = .renderedOutput,
                averagingMode: ColorAveragingMode = .linearLight, targetPeakNits: Double = 100,
                hlgAssumptions: HLGDisplayAssumptions = .init(), colorOverride: ColorOverride? = nil,
                applyDisplayTransform: Bool = true) {
        self.radius = radius
        self.samplingSpace = samplingSpace
        self.averagingMode = averagingMode
        self.targetPeakNits = targetPeakNits
        self.hlgAssumptions = hlgAssumptions
        self.colorOverride = colorOverride
        self.applyDisplayTransform = applyDisplayTransform
    }
}

/// Bounded, nonlinear sRGB reference for authoring.
public struct SDRReferenceSRGB: Sendable, Hashable, Codable {
    /// Red, green and blue in the unit interval.
    public let rgb: SIMD3<Double>
    /// Nearest 8-bit codes.
    public var rgb8: SIMD3<UInt8> {
        SIMD3(UInt8((rgb.x * 255).rounded()), UInt8((rgb.y * 255).rounded()), UInt8((rgb.z * 255).rounded()))
    }
    /// HTML-style #RRGGBB.
    public var hex: String { String(format: "#%02X%02X%02X", rgb8.x, rgb8.y, rgb8.z) }
    /// Opaque ASS color in &H00BBGGRR order.
    public var ass: String { String(format: "&H00%02X%02X%02X", rgb8.z, rgb8.y, rgb8.x) }
}

/// Source measurements and the corresponding reference display color.
public struct SampledFrameColor: Sendable, Hashable, Codable {
    /// Clamped display point, measured from the top left.
    public let normalizedPoint: CGPoint
    /// Integer center in the uncropped source.
    public let sourcePixelCoordinate: CGPoint
    /// Requested sample size, clipped at the visible border.
    public let sampleRadius: ColorSampleRadius
    /// Stage used for averaging.
    public let samplingSpace: ColorSamplingSpace
    /// Signal domain used for averaging.
    public let averagingMode: ColorAveragingMode
    /// Mean source codes with chroma reconstructed at luma centers.
    public let rawYCbCr: SIMD3<Double>?
    /// Source RGB after range expansion.
    public let encodedRGB: SIMD3<Double>
    /// Linear source RGB in cd/m².
    public let linearRGB: SIMD3<Double>
    /// Luminance of the source average in cd/m².
    public let luminanceNits: Double?
    /// Corresponding reference color after display processing.
    public let sdrReferenceSRGB: SDRReferenceSRGB
    /// A source or rendered component required clamping.
    public let isClipped: Bool
    /// A color falls outside the sRGB primary triangle.
    public let isOutOfGamut: Bool
    /// Resolved color tags and overrides.
    public let colorProvenance: ColorMetadataProvenance
    /// Processing record for this measurement.
    public let provenance: ProcessingProvenance
}

extension ImageOrientation {
    var transform: DisplayTransform {
        switch self {
        case .up: .init()
        case .upMirrored: .init(flipHorizontal: true)
        case .down: .init(rotationDegrees: 180)
        case .downMirrored: .init(flipVertical: true)
        case .leftMirrored: .init(rotationDegrees: 90, flipVertical: true)
        case .right: .init(rotationDegrees: 90)
        case .rightMirrored: .init(rotationDegrees: 90, flipHorizontal: true)
        case .left: .init(rotationDegrees: 270)
        }
    }
}

extension ColorSource {
    var transform: DisplayTransform {
        if let orientation = input?.orientation, orientation != .up { return orientation.transform }
        return pipeline.color.displayTransform ?? .init()
    }

    func coordinate(_ point: CGPoint, apply: Bool) throws -> (Int, Int) {
        let t = apply ? transform : .init()
        guard t.rotationDegrees.isFinite else { throw PixelBufferError.invalidDimensions }
        let angle = t.rotationDegrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        let c = abs(cos(angle)) < 1e-14 ? 0 : cos(angle)
        let s = abs(sin(angle)) < 1e-14 ? 0 : sin(angle)
        let sar = pipeline.color.sampleAspectRatio
        let ratio = Double(sar?.numerator ?? 1) / Double(sar?.denominator ?? 1)
        let width = Double(crop.width) * (ratio.isFinite && ratio > 0 ? ratio : 1)
        let height = Double(crop.height)
        let dx = (point.x - 0.5) * (abs(c) * width + abs(s) * height)
        let dy = (point.y - 0.5) * (abs(s) * width + abs(c) * height)
        func index(_ unit: Double, _ count: Int, _ flip: Bool) -> Int {
            let value = (flip ? 0.5 - unit : 0.5 + unit) * Double(count)
            return Int(min(Double(count - 1), max(0, value)))
        }
        return (crop.x + index((c * dx + s * dy) / width, crop.width, t.flipHorizontal),
                crop.y + index((c * dy - s * dx) / height, crop.height, t.flipVertical))
    }

    func sample(_ point: CGPoint, options: ColorSampleOptions) throws -> SampledFrameColor {
        guard point.x.isFinite, point.y.isFinite else { throw PixelBufferError.invalidDimensions }
        let location = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        let (x, y) = try coordinate(location, apply: options.applyDisplayTransform)
        let r = options.radius.rawValue / 2
        let linear = options.averagingMode == .linearLight
        var source = RGB.zero
        var rendered = RGB.zero
        var raw: RGB?
        var count = 0.0
        var clipped = false
        var outside = false
        for j in max(crop.y, y - r)...min(crop.y + crop.height - 1, y + r) {
            for i in max(crop.x, x - r)...min(crop.x + crop.width - 1, x + r) {
                let pixel = try pixel(i, j)
                let nits = pipeline.linear(pixel.rgb)
                let sdr = pipeline.sdrLinear(nits)
                guard nits.finite, sdr.finite else { throw PixelBufferError.invalidLuminance }
                if let codes = pixel.raw { raw = (raw ?? .zero) + codes }
                outside = outside || sdr.min() < -1e-9
                clipped = clipped || sdr.exceedsUnit || (pipeline.color.transferFunction != "linear" && pixel.rgb.exceedsUnit)
                source += linear ? nits : pixel.rgb
                rendered += linear ? sdr.bounded : sdr.bounded.channels(HDRColorMath.srgb)
                count += 1
            }
        }
        let nits = linear ? source / count : pipeline.linear(source / count)
        let encoded = linear ? pipeline.encoded(nits) : source / count
        let reference = options.samplingSpace == .sourceEncoded
            ? pipeline.sdrLinear(nits).bounded.channels(HDRColorMath.srgb)
            : (linear ? (rendered / count).channels(HDRColorMath.srgb) : rendered / count)
        guard nits.finite, encoded.finite, reference.finite else { throw PixelBufferError.invalidLuminance }
        return SampledFrameColor(
            normalizedPoint: location, sourcePixelCoordinate: CGPoint(x: x, y: y), sampleRadius: options.radius,
            samplingSpace: options.samplingSpace, averagingMode: options.averagingMode,
            rawYCbCr: raw.map { $0 / count }, encodedRGB: encoded, linearRGB: nits,
            luminanceNits: pipeline.luminance(nits), sdrReferenceSRGB: .init(rgb: reference.bounded),
            isClipped: clipped, isOutOfGamut: outside, colorProvenance: evidence,
            provenance: provenance("HDRColorSampler", output: "sRGB", domain: .toneMappedSDR))
    }
}

extension PsychoFrameTools {
    /// Inspects owned video planes without changing the playback clock.
    public static func sampleFrameColor(in frame: SoftwareVideoFrame, at normalizedPoint: CGPoint,
                                        options: ColorSampleOptions = .init()) throws -> SampledFrameColor {
        try ColorSource(frame: frame, options: options).sample(normalizedPoint, options: options)
    }

    /// Inspects packed CPU pixels with their original component precision.
    public static func sampleFrameColor(in input: HostPixelBufferInput, at normalizedPoint: CGPoint,
                                        options: ColorSampleOptions = .init()) throws -> SampledFrameColor {
        try ColorSource(input: input, options: options).sample(normalizedPoint, options: options)
    }

    /// Extracts a single off-clock picture and samples it in display coordinates.
    @concurrent public static func sampleFrameColor(source: MediaSource, at target: FrameExtractionTarget,
        normalizedPoint: CGPoint, options: ColorSampleOptions = .init()) async throws -> SampledFrameColor {
        let extractor = FrameExtractor(configuration: .init(source: source))
        guard let result = try await extractor.extractBatch([.init(target: target)]).first else {
            throw FrameExtractionError.outOfRange
        }
        return try ColorSource(frame: result.frame, options: options, extraction: result.provenance)
            .sample(normalizedPoint, options: options)
    }
}
