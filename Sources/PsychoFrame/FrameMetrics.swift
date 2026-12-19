import Accelerate
import Foundation

/// Reasons two pictures cannot be measured on the same sample grid.
public enum FrameMetricError: Error, Sendable, Equatable {
    /// Coded dimensions differ.
    case dimensions
    /// Container crop rectangles differ.
    case crop
    /// Component storage widths or valid precisions differ.
    case bitDepth
    /// Chroma sampling grids differ.
    case chromaSubsampling
    /// Effective primaries, matrix, transfer or range differ.
    case colorMetadata
    /// The layout or requested color conversion is unsupported.
    case unsupportedFormat
}

/// Global population statistics for one logical channel.
public struct FramePlaneMetrics: Sendable, Hashable {
    /// Logical channel name in the measurement domain.
    public let channel: String
    /// Number of active samples, excluding row padding.
    public let sampleCount: Int
    /// Peak signal to noise ratio in decibels.
    public let psnr: Double
    /// Global structural similarity using population moments.
    public let ssim: Double
}

/// Reproducible comparison of the full coded raster.
public struct FrameMetricResult: Sendable, Hashable {
    /// Domain in which differences were evaluated.
    public let domain: MeasurementDomain
    /// Y, Cb, Cr or R, G, B in channel order, or Y alone for monochrome.
    public let planes: [FramePlaneMetrics]
    /// Decibels computed from the pooled sample-weighted mean squared error.
    public let psnr: Double
    /// Sample-count weighted mean of channel SSIM values.
    public let ssim: Double
    /// Maximum valid code value, independent of the storage word width.
    public let peakSignalValue: Double
    /// Reference input and measurement recipe.
    public let provenance: ProcessingProvenance
    /// Second input identity.
    public let comparisonIdentity: FrameIdentity
}

extension PsychoFrameTools {
    /// Measures PSNR and returns the paired SSIM statistics and domain.
    public static func computePSNR(_ first: SoftwareVideoFrame, _ second: SoftwareVideoFrame,
                                   domain: MeasurementDomain) throws -> FrameMetricResult {
        try compareFrames(first, second, domain: domain)
    }

    /// Measures global SSIM and returns the paired PSNR statistics and domain.
    public static func computeSSIM(_ first: SoftwareVideoFrame, _ second: SoftwareVideoFrame,
                                   domain: MeasurementDomain) throws -> FrameMetricResult {
        try compareFrames(first, second, domain: domain)
    }

    /// Compares active samples. RGB uses nearest chroma reconstruction, normalized code values,
    /// inverse transfer for linear light, and Reinhard compression with sRGB encoding for SDR.
    public static func compareFrames(_ first: SoftwareVideoFrame, _ second: SoftwareVideoFrame,
                                     domain: MeasurementDomain) throws -> FrameMetricResult {
        guard first.codedSize == second.codedSize else { throw FrameMetricError.dimensions }
        guard first.containerCropRect == second.containerCropRect else { throw FrameMetricError.crop }
        guard first.chromaSubsampling == second.chromaSubsampling else { throw FrameMetricError.chromaSubsampling }
        let plane = first.planes[0]
        guard (first.planes + second.planes).allSatisfy({
            $0.bitDepth == plane.bitDepth && $0.validBitDepth == plane.validBitDepth
        }) else { throw FrameMetricError.bitDepth }
        let a = first.colorProvenance.effective
        let b = second.colorProvenance.effective
        guard a.primaries == b.primaries, a.yCbCrMatrix == b.yCbCrMatrix,
              a.transferFunction == b.transferFunction, a.range == b.range else { throw FrameMetricError.colorMetadata }
        guard plane.bitDepth <= 16, first.chromaSubsampling != .rgb || domain != .rawYCbCr else {
            throw FrameMetricError.unsupportedFormat
        }
        let peak = Double((1 << plane.validBitDepth) - 1)
        let raw = domain == .rawYCbCr
        let names = raw ? (first.chromaSubsampling == .gray ? ["Y"] : ["Y", "Cb", "Cr"]) : ["R", "G", "B"]
        let transform = try MetricTransform(first, domain: domain, peak: peak)
        var stats = Array(repeating: MetricMoments(), count: names.count)
        for row in 0..<first.codedSize.height {
            let left = transform.rows(first, row)
            let right = transform.rows(second, row)
            for channel in left.indices { stats[channel].add(left[channel], right[channel]) }
        }
        let planes = zip(names, stats).map { $1.result($0, peak: peak) }
        let count = Double(planes.reduce(0) { $0 + $1.sampleCount })
        let mse = stats.reduce(0) { $0 + $1.error } / count
        let score = planes.reduce(0) { $0 + $1.ssim * Double($1.sampleCount) } / count
        let id = first.identity
        let recipe = ProcessingProvenance(
            source: .init(streamID: String(id.streamIndex), fingerprint: id.sourceID.uuidString, identity: id),
            decode: .init(path: id.decodePath, pixelFormat: first.chromaSubsampling.rawValue,
                          bitDepth: plane.validBitDepth, av1FilmGrainApplied: false),
            color: first.colorProvenance,
            processing: .init(chromaReconstruction: raw ? nil : "nearest",
                              toneMapping: domain == .toneMappedSDR ? "Reinhard, sRGB" : nil),
            precision: .init(intermediateFormat: "Float64", outputFormat: "Float64"),
            environment: .init(renderer: "Accelerate vDSP, global SSIM"),
            result: .init(measurementDomain: domain))
        return .init(domain: domain, planes: planes, psnr: mse == 0 ? .infinity : 10 * log10(peak * peak / mse),
                     ssim: score, peakSignalValue: peak, provenance: recipe, comparisonIdentity: second.identity)
    }
}

private struct MetricMoments {
    var count = 0
    var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0, error = 0.0

    mutating func add(_ a: [Double], _ b: [Double]) {
        count += a.count
        x += vDSP.sum(a)
        y += vDSP.sum(b)
        xx += vDSP.dot(a, a)
        yy += vDSP.dot(b, b)
        xy += vDSP.dot(a, b)
        error += vDSP.sumOfSquares(vDSP.subtract(a, b))
    }

    func result(_ name: String, peak: Double) -> FramePlaneMetrics {
        let n = Double(count)
        let u = x / n, v = y / n
        let c1 = pow(0.01 * peak, 2), c2 = pow(0.03 * peak, 2)
        let luminance = (2 * u * v + c1) / (u * u + v * v + c1)
        let variance = max(0, xx / n - u * u) + max(0, yy / n - v * v)
        let structure = (2 * (xy / n - u * v) + c2) / (variance + c2)
        return .init(channel: name, sampleCount: count,
                     psnr: error == 0 ? .infinity : 10 * log10(peak * peak * n / error),
                     ssim: error == 0 ? 1 : min(1, max(-1, luminance * structure)))
    }
}

private struct MetricTransform {
    let domain: MeasurementDomain
    let peak: Double
    let color: ColorMetadata
    let kr: Double
    let kb: Double
    let scale: Double

    init(_ frame: SoftwareVideoFrame, domain: MeasurementDomain, peak: Double) throws {
        self.domain = domain
        self.peak = peak
        color = frame.colorProvenance.effective
        scale = (peak + 1) / 256
        switch color.resolvedYCbCrMatrixKind(width: frame.codedSize.width, height: frame.codedSize.height) {
        case .bt601: (kr, kb) = (0.299, 0.114)
        case .bt2020: (kr, kb) = (0.2627, 0.0593)
        case .fcc: (kr, kb) = (0.30, 0.11)
        case .smpte240m: (kr, kb) = (0.212, 0.087)
        default: (kr, kb) = (0.2126, 0.0722)
        }
        if domain == .linearRGB || domain == .toneMappedSDR {
            switch color.transferFunction {
            case nil, "linear", "bt709", "bt2020-10", "bt2020-12", "smpte170m", "iec61966-2-1",
                 "smpte2084", "arib-std-b67", "gamma22", "gamma28": break
            default: throw FrameMetricError.unsupportedFormat
            }
        }
        if domain != .rawYCbCr && color.yCbCrMatrix == "bt2020c" { throw FrameMetricError.unsupportedFormat }
    }

    func rows(_ frame: SoftwareVideoFrame, _ row: Int) -> [[Double]] {
        let rgb = frame.chromaSubsampling == .rgb
        let gray = frame.chromaSubsampling == .gray
        let half = frame.chromaSubsampling == .yuv420
        let y = samples(frame, 0, row)
        if domain == .rawYCbCr && (gray || (half && !row.isMultiple(of: 2))) { return [y] }
        let line = half ? row / 2 : row
        let u = gray ? [] : samples(frame, 1, line)
        let v = gray ? [] : samples(frame, 2, line)
        if domain == .rawYCbCr { return [y, u, v] }
        var output = Array(repeating: [Double](repeating: 0, count: y.count), count: 3)
        let limited = color.range == .limited
        for i in y.indices {
            let j = u.count == y.count ? i : i / 2
            let l = limited ? (y[i] / scale - 16) / 219 : y[i] / peak
            let cb = gray ? 0 : (u[j] - 128 * scale) / (limited ? 224 * scale : peak)
            let cr = gray ? 0 : (v[j] - 128 * scale) / (limited ? 224 * scale : peak)
            let r = l + 2 * (1 - kr) * cr
            let b = l + 2 * (1 - kb) * cb
            let g = (l - kr * r - kb * b) / (1 - kr - kb)
            output[0][i] = encode(rgb ? y[i] / peak : r)
            output[1][i] = encode(rgb ? u[i] / peak : g)
            output[2][i] = encode(rgb ? v[i] / peak : b)
        }
        return output
    }

    private func samples(_ frame: SoftwareVideoFrame, _ channel: Int, _ row: Int) -> [Double] {
        let index = min(channel, frame.planes.count - 1)
        let p = frame.planes[index]
        let shift = p.bitAlignment == .msb ? p.bitDepth - p.validBitDepth : 0
        let mask = (1 << p.validBitDepth) - 1
        return frame.withRow(plane: index, row: row) { bytes in
            (0..<p.width).map { x in
                let offset = x * p.components + channel - index
                let word = p.bitDepth == 8 ? Int(bytes[offset])
                    : Int(bytes.loadUnaligned(fromByteOffset: offset * 2, as: UInt16.self))
                return Double((word >> shift) & mask)
            }
        } ?? []
    }

    private func encode(_ value: Double) -> Double {
        let x = min(1, max(0, value))
        if domain == .normalizedRGB { return peak * x }
        let linear: Double
        switch color.transferFunction {
        case "linear": linear = x
        case "gamma22": linear = pow(x, 2.2)
        case "gamma28": linear = pow(x, 2.8)
        case "iec61966-2-1": linear = x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        case "smpte2084":
            let p = pow(x, 32.0 / 2523)
            linear = pow(max(0, p - 3424.0 / 4096) / (2413.0 / 128 - 2392.0 / 128 * p), 16384.0 / 2610)
        case "arib-std-b67":
            linear = x <= 0.5 ? x * x / 3 : (exp((x - 0.55991073) / 0.17883277) + 0.28466892) / 12
        default: linear = x < 0.081 ? x / 4.5 : pow((x + 0.099) / 1.099, 1 / 0.45)
        }
        if domain == .linearRGB { return peak * linear }
        let exposed = linear * (color.isPQ ? 10000 / 203.0 : color.isHLG ? 1000 / 203.0 : 1)
        let mapped = exposed / (1 + exposed)
        return peak * (mapped <= 0.0031308 ? 12.92 * mapped : 1.055 * pow(mapped, 1 / 2.4) - 0.055)
    }
}
