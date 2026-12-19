import AVFoundation
import Foundation
import Testing
@testable import PsychoFrame

struct HDRColorSamplerTests {
    @Test(arguments: [(0.508078421517399, 100.0), (0.5806888810416109, 203.0),
                      (0.751827096247041, 1000.0), (1.0, 10_000.0)])
    func pq(code: Double, nits: Double) {
        #expect(abs(HDRColorMath.pqNits(code) - nits) < 1e-8)
        #expect(abs(HDRColorMath.pq(nits) - code) < 1e-11)
    }

    @Test func hlg() {
        let display = HLGDisplayAssumptions()
        let white = display.display(.init(repeating: 0.75))
        #expect(abs(white.x - 203.15) < 0.1)
        #expect(abs(display.signal(white).y - 0.75) < 1e-10)
        let lifted = HLGDisplayAssumptions(nominalPeakNits: 500, systemGamma: 1.1, blackLift: 0.01)
        #expect(abs(lifted.display(.zero).z - 0.01) < 1e-10)
    }

    @Test func hermiteReference() throws {
        for value in [0.0, 0.1, 1, 4] { #expect(HDRColorMath.eetf(value) == value) }
        let black = pow(3424.0 / 4096, 2523.0 / 32)
        let end = (0.508078421517399 - black) / (1 - black)
        let knee = 1.5 * end - 0.5
        let t = ((0.751827096247041 - black) / (1 - black) - knee) / (1 - knee)
        let pq = pow(1 - t, 2) * (knee * (1 + 2 * t) + t * (1 - knee)) + t * t * (3 - 2 * t) * end
        let p = pow(pq * (1 - black) + black, 32.0 / 2523)
        let expected = 10_000 * pow((p - 3424 / 4096.0) / (2413 / 128.0 - 2392 / 128.0 * p), 16384.0 / 2610)
        #expect(abs(HDRColorMath.eetf(1000) - expected) < 1e-8)
        #expect(HDRColorMath.eetf(4000) > expected && HDRColorMath.eetf(4000) < 100)
        let input = try floatStill([0.7518271])
        let sample = try PsychoFrameTools.sampleFrameColor(in: input, at: .zero)
        let png = try PsychoFrameTools.encodeStillPNG(input, options: .init(configuration: stillConfiguration, mode: .sdrToneMapped()))
        let decoded = try PsychoFrameTools.decodeStillImage(from: png.pngData)
        #expect(decoded.input.data == Data(repeating: sample.sdrReferenceSRGB.rgb8.x, count: 3))
    }

    @Test func checkerboard() throws {
        let input = try HostPixelBufferInput(size: .init(width: 2, height: 2), storage: .rgb8,
            data: Data([0, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 0]), bytesPerRow: 6,
            color: .init(transferFunction: "iec61966-2-1"))
        for space in [ColorSamplingSpace.renderedOutput, .sourceEncoded] {
            var options = ColorSampleOptions(radius: .average3x3, samplingSpace: space)
            let linear = try PsychoFrameTools.sampleFrameColor(in: input, at: .zero, options: options)
            options.averagingMode = .encodedValues
            let encoded = try PsychoFrameTools.sampleFrameColor(in: input, at: .zero, options: options)
            #expect(abs(linear.sdrReferenceSRGB.rgb.x - 0.73535698) < 1e-7)
            #expect(abs(encoded.sdrReferenceSRGB.rgb.x - 0.5) < 1e-8)
            #expect(linear.linearRGB.x > encoded.linearRGB.x)
        }
    }

    @Test func cropAndRotation() throws {
        let color = ColorMetadata(primaries: "bt2020", transferFunction: "smpte2084",
            sampleAspectRatio: .init(numerator: 4, denominator: 3), displayTransform: .init(rotationDegrees: 90),
            containerCropRect: .init(x: 1, y: 1, width: 2, height: 3))
        var data = Data(count: 60)
        data[39] = 255
        let input = try HostPixelBufferInput(size: .init(width: 4, height: 5), storage: .rgb8, data: data, bytesPerRow: 12, color: color)
        let sample = try PsychoFrameTools.sampleFrameColor(in: input, at: .zero)
        #expect(sample.sourcePixelCoordinate == CGPoint(x: 1, y: 3))
        #expect(sample.isOutOfGamut && sample.isClipped)
        #expect(sample.sdrReferenceSRGB.hex == "#FF0000")
        #expect(sample.sdrReferenceSRGB.ass == "&H000000FF")
        let other = try PsychoFrameTools.sampleFrameColor(in: input, at: .init(x: 1, y: 1))
        #expect(other.sourcePixelCoordinate == CGPoint(x: 2, y: 1))
    }

    @Test(arguments: [YCbCrMatrixKind.bt601, .bt709, .bt2020])
    func videoRanges(matrix: YCbCrMatrixKind) {
        let limited = YCbCrConversion(matrix: matrix, full: false, bits: 10)
        #expect(limited.rgb(.init(64, 512, 512)) == .zero)
        #expect(abs(limited.rgb(.init(940, 512, 512)).y - 1) < 1e-12)
        let full = YCbCrConversion(matrix: matrix, full: true, bits: 8)
        let rgb = RGB(0.2, 0.4, 0.7)
        #expect((full.rgb(full.codes(rgb)) - rgb).channels(abs).max() < 1e-12)
    }

    private func movie(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        try #require(status == kCVReturnSuccess)
        guard let buffer else { throw PixelBufferError.invalidFormat }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 255, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let frame = CVReadOnlyPixelBuffer(unsafeBuffer: buffer)
        for i in 0..<4 { try await receiver.append(frame, with: CMTime(value: Int64(i), timescale: 24)) }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    @Test @MainActor func offClockAndController() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await movie(url)
        let source = MediaSource.file(url)
        for radius in [ColorSampleRadius.point1x1, .average3x3, .average5x5] {
            let sample = try await PsychoFrameTools.sampleFrameColor(source: source, at: .frameIndex(1),
                normalizedPoint: .init(x: 0.5, y: 0.5), options: .init(radius: radius))
            #expect(sample.rawYCbCr != nil && sample.sdrReferenceSRGB.rgb.x > 0.95)
            #expect(sample.sampleRadius == radius)
        }
        let controller = PsychoFrameController()
        _ = try await controller.open(source)
        controller.colorOverride = .init(matrix: .bt709)
        do {
            let sample = try await controller.sampleCurrentFrameColor(at: .zero)
            #expect(sample.colorProvenance.effective.yCbCrMatrix == "bt709")
        } catch {
            await controller.close()
            throw error
        }
        await controller.close()
    }
}
