import Foundation
import simd
import ReelCore

/// Reference display for the BT.2100 HLG opto-optical transfer function.
public struct HLGDisplayAssumptions: Sendable, Hashable, Codable {
    /// Peak white in cd/m².
    public var nominalPeakNits: Double
    /// Surround and display dependent system exponent.
    public var systemGamma: Double
    /// Black level in cd/m², applied as the BT.2100 signal lift.
    public var blackLift: Double

    /// Creates a display model, defaulting to a 1,000 nit reference monitor.
    public init(nominalPeakNits: Double = 1_000, systemGamma: Double = 1.2, blackLift: Double = 0) {
        self.nominalPeakNits = nominalPeakNits
        self.systemGamma = systemGamma
        self.blackLift = blackLift
    }

    private var beta: Double { sqrt(3 * pow(blackLift / nominalPeakNits, 1 / systemGamma)) }

    func validate() throws {
        guard (0...10_000).contains(nominalPeakNits), nominalPeakNits > 0, systemGamma.isFinite,
              systemGamma > 0, blackLift >= 0, beta < 1 else { throw PixelBufferError.invalidLuminance }
    }

    func display(_ encoded: RGB) -> RGB {
        let lift = beta
        let scene = encoded.channels { HDRColorMath.inverseHLG(lift + (1 - lift) * $0) }
        let y = HDRColorMath.luma2020(scene)
        return y > 0 ? scene * (nominalPeakNits * pow(y, systemGamma - 1)) : .zero
    }

    func signal(_ display: RGB) -> RGB {
        let normalized = display / nominalPeakNits
        let y = HDRColorMath.luma2020(normalized)
        guard y > 0 else { return .zero }
        let scene = normalized * pow(y, 1 / systemGamma - 1)
        let lift = beta
        return scene.channels { (HDRColorMath.hlg($0) - lift) / (1 - lift) }
    }
}

typealias RGB = SIMD3<Double>

extension SIMD3 where Scalar == Double {
    func channels(_ f: (Double) -> Double) -> Self { Self(f(x), f(y), f(z)) }
    var bounded: Self { simd_clamp(self, .zero, Self(repeating: 1)) }
    var exceedsUnit: Bool { min() < -1e-9 || max() > 1 + 1e-9 }
    var finite: Bool { x.isFinite && y.isFinite && z.isFinite }
}

extension LinearLuminanceScale {
    var white: Double {
        switch self {
        case .absoluteNits: 1
        case .sdrReferenceWhite(let nits), .normalizedPeak(let nits): nits
        }
    }
}

enum HDRColorMath {
    private static let m1 = 2610.0 / 16384
    private static let m2 = 2523.0 / 32
    private static let c1 = 3424.0 / 4096
    private static let c2 = 2413.0 / 128
    private static let c3 = 2392.0 / 128

    static func pqNits(_ value: Double) -> Double {
        let p = pow(min(1, max(0, value)), 1 / m2)
        return 10_000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }

    static func pq(_ nits: Double) -> Double {
        let p = pow(min(1, max(0, nits / 10_000)), m1)
        return pow((c1 + c2 * p) / (1 + c3 * p), m2)
    }

    private static let a = 0.17883277
    private static let b = 1 - 4 * a
    private static let c = 0.5 - a * log(4 * a)

    static func hlg(_ scene: Double) -> Double {
        scene <= 1.0 / 12 ? sqrt(max(0, 3 * scene)) : a * log(12 * scene - b) + c
    }

    static func inverseHLG(_ signal: Double) -> Double {
        signal <= 0.5 ? pow(max(0, signal), 2) / 3 : (exp((signal - c) / a) + b) / 12
    }

    static func srgb(_ linear: Double) -> Double {
        linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
    }

    static func inverseSRGB(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    static func bt709(_ linear: Double) -> Double {
        linear < 0.018 ? linear * 4.5 : 1.099 * pow(linear, 0.45) - 0.099
    }

    static func inverse709(_ value: Double) -> Double {
        value < 0.081 ? value / 4.5 : pow((value + 0.099) / 1.099, 1 / 0.45)
    }

    // BT.2390 section 5.4.1, zero source and display black. Normalize in PQ space.
    static func eetf(_ nits: Double, sourcePeak: Double = 10_000, targetPeak: Double = 100) -> Double {
        guard nits > 0, sourcePeak > targetPeak else { return min(max(0, nits), targetPeak) }
        let black = pq(0)
        let span = pq(sourcePeak) - black
        let high = (pq(targetPeak) - black) / span
        let knee = 1.5 * high - 0.5
        let signal = min(1, (pq(nits) - black) / span)
        guard signal > knee else { return nits }
        let t = (signal - knee) / (1 - knee)
        let smooth = t * t * (3 - 2 * t)
        let mapped = knee + (high - knee) * smooth + t * (1 - t) * (1 - t) * (1 - knee)
        return min(targetPeak, pqNits(mapped * span + black))
    }

    static func luma2020(_ rgb: RGB) -> Double { dot(rgb, RGB(0.2627, 0.6780, 0.0593)) }

    // D65 linear RGB to XYZ. Inverses share the same coefficients for reversible conversions.
    static let rec709 = simd_double3x3(rows: [
        RGB(0.4123907993, 0.3575843394, 0.1804807884),
        RGB(0.2126390059, 0.7151686788, 0.0721923154),
        RGB(0.0193308187, 0.1191947798, 0.9505321522)
    ])
    static let rec2020 = simd_double3x3(rows: [
        RGB(0.6369580483, 0.1446169036, 0.1688809752),
        RGB(0.2627002120, 0.6779980715, 0.0593017165),
        RGB(0, 0.0280726930, 1.0609850577)
    ])
    static let p3 = simd_double3x3(rows: [
        RGB(0.4865709486, 0.2656676932, 0.1982172852),
        RGB(0.2289745641, 0.6917385218, 0.0792869141),
        RGB(0, 0.0451133819, 1.0439443689)
    ])
}

struct YCbCrConversion {
    let weights: RGB
    let offset: RGB
    let scale: RGB

    init(matrix: YCbCrMatrixKind, full: Bool, bits: Int) {
        weights = switch matrix {
        case .bt601: RGB(0.299, 0.587, 0.114)
        case .bt2020: RGB(0.2627, 0.678, 0.0593)
        case .smpte240m: RGB(0.212, 0.701, 0.087)
        case .fcc: RGB(0.30, 0.59, 0.11)
        default: RGB(0.2126, 0.7152, 0.0722)
        }
        let factor = exp2(Double(bits) - 8)
        offset = RGB(full ? 0 : 16, 128, 128) * factor
        scale = full ? RGB(repeating: 256 * factor - 1) : RGB(219, 224, 224) * factor
    }

    func rgb(_ codes: RGB) -> RGB {
        let v = (codes - offset) / scale
        let r = v.x + 2 * (1 - weights.x) * v.z
        let b = v.x + 2 * (1 - weights.z) * v.y
        return RGB(r, (v.x - r * weights.x - b * weights.z) / weights.y, b)
    }

    func codes(_ rgb: RGB) -> RGB {
        let y = dot(rgb, weights)
        return offset + scale * RGB(y, (rgb.z - y) / (2 * (1 - weights.z)), (rgb.x - y) / (2 * (1 - weights.x)))
    }
}

struct ColorPipeline {
    let color: ColorMetadata
    let scale: LinearLuminanceScale
    let hlg: HLGDisplayAssumptions
    let target: Double
    let to709: simd_double3x3
    let to2020: simd_double3x3
    let peak: Double
    let toneMaps: Bool

    init(_ color: ColorMetadata, scale: LinearLuminanceScale, hlg: HLGDisplayAssumptions, target: Double) throws {
        try hlg.validate()
        guard target > 0, target <= 10_000, scale.white.isFinite, scale.white > 0 else {
            throw PixelBufferError.invalidLuminance
        }
        self.color = color
        self.scale = scale
        self.hlg = hlg
        self.target = target
        let source = switch color.primaries {
        case "bt2020": HDRColorMath.rec2020
        case "smpte432", "displayP3": HDRColorMath.p3
        default: HDRColorMath.rec709
        }
        to709 = HDRColorMath.rec709.inverse * source
        to2020 = HDRColorMath.rec2020.inverse * source
        toneMaps = color.isHDRTransfer || color.transferFunction == "linear"
        if color.isHLG { peak = hlg.nominalPeakNits }
        else if case .normalizedPeak(let nits) = scale, color.transferFunction == "linear" { peak = min(nits, 10_000) }
        else { peak = 10_000 }
    }

    func linear(_ rgb: RGB) -> RGB {
        switch color.transferFunction {
        case "smpte2084": rgb.channels(HDRColorMath.pqNits)
        case "arib-std-b67": hlg.display(rgb.bounded)
        case "linear": rgb * scale.white
        case "bt709", "smpte170m", "bt2020-10", "bt2020-12": rgb.channels(HDRColorMath.inverse709) * scale.white
        case "bt470m": rgb.channels { pow(max(0, $0), 2.2) } * scale.white
        default: rgb.channels(HDRColorMath.inverseSRGB) * scale.white
        }
    }

    func encoded(_ nits: RGB) -> RGB {
        let unit = nits / scale.white
        switch color.transferFunction {
        case "smpte2084": return nits.channels(HDRColorMath.pq)
        case "arib-std-b67": return hlg.signal(nits)
        case "linear": return unit
        case "bt709", "smpte170m", "bt2020-10", "bt2020-12": return unit.channels(HDRColorMath.bt709)
        case "bt470m": return unit.channels { pow(max(0, $0), 1 / 2.2) }
        default: return unit.channels(HDRColorMath.srgb)
        }
    }

    func luminance(_ nits: RGB) -> Double { HDRColorMath.luma2020(to2020 * nits) }

    func sdrLinear(_ nits: RGB) -> RGB {
        let rgb = to709 * nits
        guard toneMaps else { return rgb / scale.white }
        let y = luminance(nits)
        guard y > 0 else { return rgb / target }
        let mapped = HDRColorMath.eetf(y, sourcePeak: peak, targetPeak: target)
        return rgb * (mapped / y / target)
    }
}

struct SourcePixel {
    var rgb: RGB
    var alpha: Double = 1
    var raw: RGB?
}

struct ColorSource {
    let input: HostPixelBufferInput?
    let frame: SoftwareVideoFrame?
    let pipeline: ColorPipeline
    let evidence: ColorMetadataProvenance
    let crop: VideoCropRect
    let cropped: Bool
    let conversion: YCbCrConversion
    let extraction: ProcessingProvenance?
    let hasAlpha: Bool

    init(input: HostPixelBufferInput? = nil, frame: SoftwareVideoFrame? = nil, options: ColorSampleOptions,
         scale: LinearLuminanceScale = .sdrReferenceWhite(), extraction: ProcessingProvenance? = nil) throws {
        guard let size = input?.size ?? frame?.codedSize else { throw PixelBufferError.invalidFormat }
        self.input = input
        self.frame = frame
        self.extraction = extraction
        let original = frame?.colorProvenance ?? ColorMetadataProvenance(container: input?.color)
        evidence = ColorMetadataProvenance(container: original.container, bitstream: original.bitstream,
                                           perFrame: original.perFrame, override: options.colorOverride ?? original.override)
        let color = evidence.effective
        pipeline = try ColorPipeline(color, scale: input?.linearLuminanceScale ?? scale,
                                     hlg: options.hlgAssumptions, target: options.targetPeakNits)
        let full = VideoCropRect(x: 0, y: 0, width: size.width, height: size.height)
        crop = frame?.containerCropRect ?? color.containerCropRect ?? full
        guard crop.x >= 0, crop.y >= 0, crop.width > 0, crop.height > 0,
              crop.x <= size.width - crop.width, crop.y <= size.height - crop.height else {
            throw PixelBufferError.invalidDimensions
        }
        cropped = crop != full
        let bits = frame?.planes.first?.validBitDepth ?? (input?.storage == .rgb16 || input?.storage == .rgba16 ? 16 : 8)
        conversion = YCbCrConversion(matrix: color.resolvedYCbCrMatrixKind(width: size.width, height: size.height),
                                     full: color.range == .full, bits: bits)
        hasAlpha = input.map { $0.alphaMode != .none } ?? (frame?.planes.first?.components == 4)
        if let input, input.storage.bytesPerPixel == nil { throw PixelBufferError.invalidFormat }
        if let frame, frame.planes.contains(where: { $0.validBitDepth != bits }) { throw PixelBufferError.invalidFormat }
    }

    func pixel(_ x: Int, _ y: Int) throws -> SourcePixel {
        var value: SourcePixel
        if let input, let stride = input.storage.bytesPerPixel {
            value = input.data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let base = y * input.bytesPerRow + x * stride
                func component(_ i: Int) -> Double {
                    switch input.storage {
                    case .rgb8, .rgba8: Double(bytes[base + i]) / 255
                    case .rgba32Float: Double(bytes.loadUnaligned(fromByteOffset: base + i * 4, as: Float.self))
                    case .rgba16Float: Double(bytes.loadUnaligned(fromByteOffset: base + i * 2, as: Float16.self))
                    default: Double(bytes.loadUnaligned(fromByteOffset: base + i * 2, as: UInt16.self)) / 65535
                    }
                }
                return SourcePixel(rgb: RGB(component(0), component(1), component(2)), alpha: hasAlpha ? component(3) : 1)
            }
            if input.alphaMode == .premultiplied { value.rgb = value.alpha > 0 ? value.rgb / value.alpha : .zero }
        } else if let frame {
            value = try videoPixel(frame, x, y)
        } else { throw PixelBufferError.invalidFormat }
        if value.raw == nil, pipeline.color.range == .limited {
            value.rgb = (value.rgb * (conversion.scale.y * (256 / 224.0) - 1) - conversion.offset.x) / conversion.scale.x
        }
        guard value.rgb.finite, value.alpha.isFinite else { throw PixelBufferError.invalidLuminance }
        return value
    }

    private func videoPixel(_ frame: SoftwareVideoFrame, _ x: Int, _ y: Int) throws -> SourcePixel {
        func read(_ plane: Int, _ col: Int, _ row: Int, _ channel: Int = 0) throws -> Double {
            let p = frame.planes[plane]
            let offset = (col * p.components + channel) * (p.bitDepth / 8)
            guard let value = frame.withRow(plane: plane, row: row, { bytes -> Double in
                if p.bitDepth == 32 { return Double(bytes.loadUnaligned(fromByteOffset: offset, as: Float.self)) }
                let word = p.bitDepth == 8 ? UInt16(bytes[offset]) : bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                let shifted = p.bitAlignment == .msb ? word >> (p.bitDepth - p.validBitDepth) : word
                return Double(shifted & (UInt16.max >> (16 - p.validBitDepth)))
            }) else { throw PixelBufferError.insufficientStorage }
            return value
        }
        let p = frame.planes[0]
        if frame.chromaSubsampling == .rgb {
            let factor = p.bitDepth == 32 ? 1 : exp2(Double(p.validBitDepth)) - 1
            func channel(_ i: Int) throws -> Double {
                try (p.components == 1 ? read(i, x, y) : read(0, x, y, i)) / factor
            }
            return try SourcePixel(rgb: RGB(channel(0), channel(1), channel(2)), alpha: hasAlpha ? channel(3) : 1)
        }
        guard p.bitDepth <= 16 else { throw PixelBufferError.invalidFormat }
        var codes = conversion.offset
        codes.x = try read(0, x, y)
        if frame.chromaSubsampling != .gray {
            let chroma = frame.planes[1]
            let siting = pipeline.color.chromaSiting
            let left = siting == .left || siting == .topLeft || siting == .bottomLeft
            let top = siting == .top || siting == .topLeft
            let bottom = siting == .bottom || siting == .bottomLeft
            let cx = chroma.width == p.width ? Double(x) : (Double(x) - (left ? 0 : 0.5)) / 2
            let cy = chroma.height == p.height ? Double(y) : (Double(y) - (top ? 0 : bottom ? 1 : 0.5)) / 2
            func interpolate(_ i: Int) throws -> Double {
                func row(_ j: Int) throws -> Double {
                    func sample(_ k: Int) throws -> Double {
                        try read(frame.isBiPlanar ? 1 : i, max(0, min(chroma.width - 1, k)),
                                 max(0, min(chroma.height - 1, j)), frame.isBiPlanar ? i - 1 : 0)
                    }
                    let a = try sample(Int(floor(cx)))
                    return try a + (sample(Int(floor(cx)) + 1) - a) * (cx - floor(cx))
                }
                let a = try row(Int(floor(cy)))
                return try a + (row(Int(floor(cy)) + 1) - a) * (cy - floor(cy))
            }
            codes.y = try interpolate(1)
            codes.z = try interpolate(2)
        }
        return SourcePixel(rgb: conversion.rgb(codes), raw: codes)
    }

    func provenance(_ renderer: String, output: String, domain: MeasurementDomain, warnings: [String] = [],
                    decoded: Bool = false) -> ProcessingProvenance {
        let id = frame?.identity ?? FrameIdentity(
            sourceID: UUID(), streamIndex: 0, bdmvSegmentOccurrence: nil, originalPTS: nil, originalDTS: nil,
            originalDuration: nil, normalizedTimelinePTS: RationalTime(rawPTS: 0, timebase: Rational(1, 1)),
            presentationIndex: 0, decoderInstanceID: UUID(), decodePath: .offClockSoftware,
            timestampProvenance: .interpolated, timingConfidence: .estimated)
        let format = input.map { String(describing: $0.storage) } ?? String(describing: frame?.chromaSubsampling)
        let tone = domain == .toneMappedSDR && pipeline.toneMaps
        return ProcessingProvenance(
            source: extraction?.source ?? .init(streamID: String(id.streamIndex), fingerprint: id.sourceID.uuidString, identity: id),
            decode: extraction?.decode ?? .init(path: id.decodePath, pixelFormat: format,
                                                 bitDepth: pipeline.color.bitDepth, av1FilmGrainApplied: false),
            color: evidence,
            processing: .init(crop: cropped && !decoded ? crop : nil,
                              chromaReconstruction: frame.map { $0.chromaSubsampling != .rgb && $0.chromaSubsampling != .gray } == true ? "bilinear" : nil,
                              toneMapping: tone ? "BT.2390" : nil,
                              toneMappingParameters: tone ? ["targetPeakNits": pipeline.target, "sourcePeakNits": pipeline.peak] : [:]),
            precision: .init(intermediateFormat: decoded ? format : "RGB Float64", outputFormat: output),
            environment: .init(renderer: renderer), result: .init(warnings: warnings, measurementDomain: domain))
    }
}
