import Foundation
import Metal
@testable import PsychoFrame
import Testing

struct VideoScopesTests {
    private let config = PsychoFrameConfiguration(enabledCapabilities: [.videoScopes])

    private func gray(crop: VideoCropRect? = nil) throws -> SoftwareVideoFrame {
        let color = ColorMetadata(primaries: "bt709", transferFunction: "bt709", yCbCrMatrix: "bt709",
                                  range: .full, containerCropRect: crop)
        let identity = FrameIdentity(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: .init(milliseconds: 0),
                                     decodePath: .offClockSoftware, timestampProvenance: .pts, timingConfidence: .exact)
        let y = try SoftwarePlaneDescriptor(width: 8, height: 4, bytesPerRow: 8, bitDepth: 8)
        let uv = try SoftwarePlaneDescriptor(width: 4, height: 2, bytesPerRow: 8, bitDepth: 8, byteOffset: 32, components: 2)
        return try .init(data: Data(repeating: 128, count: 48), planes: [y, uv], chromaSubsampling: .yuv420,
                         codedSize: .init(width: 8, height: 4), identity: identity, colorProvenance: .init(container: color))
    }

    @Test func disabledBeforeMetal() async throws {
        let engine = VideoScopeEngine()
        let frame = try gray()
        do {
            _ = try await engine.computeVideoScopes(for: frame)
            Issue.record("Unexpected scope pass")
        } catch TimelineError.disabled(.videoScopes) {}
        if let device = MTLCreateSystemDefaultDevice() {
            let tap = try TappedMetalFrame(softwareFrame: frame, device: device)
            do {
                _ = try await engine.computeVideoScopes(for: tap)
                Issue.record("Unexpected Metal pass")
            } catch TimelineError.disabled(.videoScopes) {}
        }
        #expect(await !engine.hasPipeline)
    }

    @Test func neutralField() async throws {
        let request = VideoScopeRequest(columns: 4)
        let result = try await PsychoFrameTools.computeVideoScopes(for: gray(), request: request, configuration: config)
        let hist = try #require(result.histogram)
        for channel in [hist.luma, hist.red, hist.green, hist.blue] {
            #expect(channel.counts[128] == 32)
            #expect(channel.counts.reduce(0, +) == 32)
            #expect(abs(channel.mean - 128.0 / 255) < 1e-12)
            #expect(channel.minimum == channel.maximum)
            #expect(channel.clippedPixels == 0)
        }
        let wave = try #require(result.waveform)
        #expect(Array(wave.counts[512..<516]) == [8, 8, 8, 8])
        #expect(wave.counts.reduce(0, +) == 32)
        let grid = try #require(result.vectorscope)
        #expect(grid.counts[128 * 256 + 128] == 32)
        #expect(grid.counts.reduce(0, +) == 32)
        #expect(result.pixelProbe?.rawYCbCr == SIMD3(repeating: 128))
    }

    @Test(arguments: [0, 1, 2])
    func primary(_ channel: Int) async throws {
        var bytes = Data([0, 0, 0, 255])
        bytes[channel] = 255
        let input = try HostPixelBufferInput(size: .init(width: 1, height: 1), storage: .rgba8, data: bytes,
                                             bytesPerRow: 4, color: .init(yCbCrMatrix: "bt709", range: .full))
        let request = VideoScopeRequest(kinds: [.parade, .vectorscope], columns: 2)
        let result = try await PsychoFrameTools.computeVideoScopes(for: input, request: request, configuration: config)
        let parade = try #require(result.parade)
        for (i, plot) in [parade.red, parade.green, parade.blue].enumerated() {
            #expect(plot.counts[i == channel ? 510 : 0] == 1)
        }
        let grid = try #require(result.vectorscope)
        let i = try #require(grid.counts.firstIndex(of: 1))
        #expect((i % 256 > 128) == (channel == 2))
        #expect((i / 256 > 128) == (channel == 0))
        #expect(result.histogram == nil && result.waveform == nil && result.falseColor == nil && result.pixelProbe == nil)
    }

    @Test func pqReference() async throws {
        // Independent ST 2084 signals for neutral 10, 203, 1000 and 4000 cd/m².
        let signals = [0.29969909242098597, 0.5806888810416109, 0.751827096247041, 0.9025723933109373]
        let expected = [10.0, 203, 1000, 4000]
        let colors: [[UInt8]] = [[44, 80, 230, 255], [40, 220, 240, 255], [255, 131, 12, 255], [245, 35, 42, 255]]
        for (index, signal) in signals.enumerated() {
            let bytes = [Float(signal), Float(signal), Float(signal), 1].withUnsafeBytes { Data($0) }
            let input = try HostPixelBufferInput(size: .init(width: 1, height: 1), storage: .rgba32Float, data: bytes,
                                                 bytesPerRow: 16, color: .init(primaries: "bt2020", transferFunction: "smpte2084", range: .full))
            let result = try await PsychoFrameTools.computeVideoScopes(for: input, request: .init(kinds: [.pixelProbe, .falseColor]),
                                                                       configuration: config)
            let nits = try #require(result.pixelProbe?.luminanceNits)
            #expect(abs(nits - expected[index]) < 0.002)
            #expect(result.falseColor?.rgba8 == Data(colors[index]))
        }
    }

    @Test func cropAndOverride() async throws {
        let frame = try gray(crop: .init(x: 2, y: 1, width: 4, height: 2))
        let request = VideoScopeRequest(kinds: [.pixelProbe], point: .init(x: 1, y: 0),
                                        colorOverride: .init(transfer: .hlg, range: .limited, chromaLocation: .left, fieldOrder: .progressive))
        let result = try await PsychoFrameTools.computeVideoScopes(for: frame, request: request, configuration: config)
        let probe = try #require(result.pixelProbe)
        #expect(probe.sourcePixelCoordinate == CGPoint(x: 5, y: 1))
        #expect(abs(probe.normalizedRGB.x - 112.0 / 219) < 1e-12)
        #expect(result.colorProvenance.effective.fieldOrder == .progressive)
        #expect(result.colorProvenance.effective.chromaSiting == .left)
        let reference = try PsychoFrameTools.sampleFrameColor(in: frame, at: request.point, options: .init(colorOverride: request.colorOverride))
        #expect(probe.luminanceNits == reference.luminanceNits)
    }

    @Test func metalParityAndLifetime() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let frame = try gray(crop: .init(x: 1, y: 1, width: 6, height: 2))
        let engine = VideoScopeEngine(configuration: config)
        let reference = try await engine.computeVideoScopes(for: frame)
        #expect(await !engine.hasPipeline)
        weak var released: TappedMetalFrame?
        do {
            let tap = try TappedMetalFrame(softwareFrame: frame, device: device)
            released = tap
            let result = try await engine.computeVideoScopes(for: tap)
            #expect(await engine.hasPipeline)
            #expect(result.pixelProbe?.rawYCbCr == reference.pixelProbe?.rawYCbCr)
            #expect(result.histogram?.luma.counts == reference.histogram?.luma.counts)
            #expect(result.waveform?.counts == reference.waveform?.counts)
            #expect(result.parade?.green.counts == reference.parade?.green.counts)
            #expect(result.vectorscope?.counts == reference.vectorscope?.counts)
            #expect(result.falseColor?.rgba8 == reference.falseColor?.rgba8)
        }
        #expect(released == nil)
    }

    @Test func metalRGBA() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let red: [UInt8] = [255, 0, 0, 255]
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: red, bytesPerRow: 4)
        let engine = VideoScopeEngine(configuration: config)
        let value = try await engine.computeVideoScopes(for: texture, color: .init(yCbCrMatrix: "bt709", range: .full))
        #expect(value.pixelProbe?.normalizedRGB == SIMD3(1, 0, 0))
        #expect(value.histogram?.red.counts.last == 1)
        #expect(value.histogram?.luma.counts[54] == 1)
    }
}
