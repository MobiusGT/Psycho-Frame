import Foundation
import Testing
@testable import PsychoFrame

func metricFixture(_ value: Int, depth: Int = 8, size: Int = 8, sampling: ChromaSubsampling = .yuv420,
                   matrix: String = "bt709", crop: VideoCropRect? = nil, msb: Bool = false,
                   identity: FrameIdentity? = nil, dolbyVision: DolbyVisionMetadata? = nil) throws -> SoftwareVideoFrame {
    let bytes = depth > 8 ? 2 : 1
    var planes: [SoftwarePlaneDescriptor] = []
    var data = Data()
    for i in 0..<3 {
        let width = i > 0 && sampling != .yuv444 ? size / 2 : size
        let height = i > 0 && sampling == .yuv420 ? size / 2 : size
        let stride = width * bytes + 4
        planes.append(try .init(width: width, height: height, bytesPerRow: stride, bitDepth: 8 * bytes,
                                validBitDepth: depth, bitAlignment: msb ? .msb : .lsb, byteOffset: data.count))
        for _ in 0..<height {
            for _ in 0..<width {
                let word = msb ? value << (8 * bytes - depth) : value
                data.append(UInt8(truncatingIfNeeded: word))
                if bytes == 2 { data.append(UInt8(word >> 8)) }
            }
            data.append(contentsOf: [11, 22, 33, 44])
        }
    }
    let id = identity ?? FrameIdentity(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: .init(milliseconds: 0),
                                       decodePath: .softwareRaw, timestampProvenance: .pts, timingConfidence: .exact)
    let color = ColorMetadata(primaries: "bt709", transferFunction: "bt709", yCbCrMatrix: matrix,
                              range: .full, bitDepth: depth, containerCropRect: crop)
    return try .init(data: data, planes: planes, chromaSubsampling: sampling, codedSize: .init(width: size, height: size),
                     identity: id, colorProvenance: .init(container: color), dolbyVision: dolbyVision)
}

struct FrameMetricsTests {
    @Test(arguments: [8, 10])
    func identicalAndConstantError(depth: Int) throws {
        let first = try metricFixture(100, depth: depth)
        let same = try PsychoFrameTools.compareFrames(first, first, domain: .rawYCbCr)
        #expect(same.planes.count == 3)
        #expect(same.planes.allSatisfy { $0.psnr == .infinity && $0.ssim == 1 })
        #expect(same.psnr == .infinity && same.ssim == 1)
        let step = depth == 8 ? 1 : 2
        let peak = depth == 8 ? 255.0 : 1023.0
        let second = try metricFixture(100 + step, depth: depth, msb: true)
        let result = try PsychoFrameTools.computePSNR(first, second, domain: .rawYCbCr)
        let expected = 20 * log10(peak / Double(step))
        #expect(result.peakSignalValue == peak)
        #expect(abs(result.psnr - expected) < 1e-4)
        #expect(result.planes.allSatisfy { abs($0.psnr - expected) < 1e-4 })
    }

    @Test func uniformSSIM() throws {
        let score = try PsychoFrameTools.computeSSIM(metricFixture(100), metricFixture(120), domain: .rawYCbCr)
        let c1 = 2.55 * 2.55
        let expected = (24000 + c1) / (24400 + c1)
        #expect(abs(score.ssim - expected) < 1e-5)
        #expect(score.planes.allSatisfy { abs($0.ssim - expected) < 1e-5 })
    }

    @Test func domainAndProvenance() throws {
        let a = try metricFixture(100)
        let b = try metricFixture(120)
        let domains: [MeasurementDomain] = [.rawYCbCr, .normalizedRGB, .linearRGB, .toneMappedSDR]
        let results = try domains.map { try PsychoFrameTools.compareFrames(a, b, domain: $0) }
        #expect(results.map(\.domain) == domains)
        #expect(results.compactMap { $0.provenance.result.measurementDomain } == domains)
        #expect(Set(results.map(\.psnr)).count == 4)
    }

    @Test func mismatchRejection() throws {
        let a = try metricFixture(100)
        let cases: [(SoftwareVideoFrame, FrameMetricError)] = try [
            (metricFixture(100, size: 6), .dimensions),
            (metricFixture(100, crop: .init(x: 0, y: 0, width: 4, height: 4)), .crop),
            (metricFixture(100, depth: 10), .bitDepth),
            (metricFixture(100, sampling: .yuv422), .chromaSubsampling),
            (metricFixture(100, matrix: "bt2020nc"), .colorMetadata)
        ]
        for (b, failure) in cases {
            #expect(throws: failure) { try PsychoFrameTools.compareFrames(a, b, domain: .rawYCbCr) }
        }
    }
}
