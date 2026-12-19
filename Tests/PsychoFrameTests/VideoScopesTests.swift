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

    @Test func metalBufferReuseAndShrinkUnderSustainedPolling() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let width = 1_024
        let height = 512
        let color = ColorMetadata(primaries: "bt709", transferFunction: "bt709", yCbCrMatrix: "bt709", range: .full)
        let identity = FrameIdentity(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: .init(milliseconds: 0),
                                     decodePath: .offClockSoftware, timestampProvenance: .pts, timingConfidence: .exact)
        let y = try SoftwarePlaneDescriptor(width: width, height: height, bytesPerRow: width, bitDepth: 8)
        let uv = try SoftwarePlaneDescriptor(width: width / 2, height: height / 2, bytesPerRow: width,
                                             bitDepth: 8, byteOffset: width * height, components: 2)
        let frame = try SoftwareVideoFrame(
            data: Data(repeating: 128, count: width * height * 3 / 2),
            planes: [y, uv],
            chromaSubsampling: .yuv420,
            codedSize: .init(width: width, height: height),
            identity: identity,
            colorProvenance: .init(container: color)
        )
        let tap = try TappedMetalFrame(softwareFrame: frame, device: device)
        let engine = VideoScopeEngine(configuration: config)
        let largeRequest = VideoScopeRequest(kinds: [.falseColor, .histogram])
        _ = try await engine.computeVideoScopes(for: tap, request: largeRequest)
        let peakBytes = await engine.scratchBufferByteCount
        #expect(peakBytes >= width * height * 4)

        for _ in 0..<24 {
            _ = try await engine.computeVideoScopes(for: tap, request: largeRequest)
        }
        #expect(await engine.scratchBufferByteCount == peakBytes)

        // Switching to a small scope releases the oversized scratch buffers instead of pinning peak GPU memory.
        _ = try await engine.computeVideoScopes(for: tap, request: .init(kinds: [.histogram]))
        let histBytes = await engine.scratchBufferByteCount
        #expect(histBytes > 0 && histBytes < 300 * 1024)

        _ = try await engine.computeVideoScopes(for: tap, request: .init(kinds: [.pixelProbe]))
        let probeBytes = await engine.scratchBufferByteCount
        #expect(probeBytes > 0 && probeBytes <= 8 * 1024)
    }

    @Test func tenBitPQMetalMatchesCPUAcrossAllScopes() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let width = 8
        let height = 4
        let color = ColorMetadata(primaries: "bt2020", transferFunction: "smpte2084", yCbCrMatrix: "bt2020nc",
                                  range: .limited, bitDepth: 10)
        let identity = FrameIdentity(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: .init(milliseconds: 0),
                                     decodePath: .offClockSoftware, timestampProvenance: .pts, timingConfidence: .exact)
        var yPlane = [UInt16]()
        for row in 0..<height {
            for col in 0..<width {
                // MSB-aligned 10-bit P010 values across PQ range (limited 64..940 -> shifted left by 6).
                let luma10 = UInt16(120 + (row * 8 + col) * 22)
                yPlane.append(luma10 << 6)
            }
        }
        var uvPlane = [UInt16]()
        for row in 0..<(height / 2) {
            for col in 0..<(width / 2) {
                let cb10 = UInt16(460 + col * 30)
                let cr10 = UInt16(560 - row * 40)
                uvPlane.append(cb10 << 6)
                uvPlane.append(cr10 << 6)
            }
        }
        var raw = Data()
        yPlane.withUnsafeBytes { raw.append(contentsOf: $0) }
        let uvOffset = raw.count
        uvPlane.withUnsafeBytes { raw.append(contentsOf: $0) }

        let yDesc = try SoftwarePlaneDescriptor(
            width: width, height: height, bytesPerRow: width * 2,
            bitDepth: 16, validBitDepth: 10, bitAlignment: .msb
        )
        let uvDesc = try SoftwarePlaneDescriptor(
            width: width / 2, height: height / 2, bytesPerRow: width * 2,
            bitDepth: 16, validBitDepth: 10, bitAlignment: .msb, byteOffset: uvOffset, components: 2
        )
        let frame = try SoftwareVideoFrame(data: raw, planes: [yDesc, uvDesc], chromaSubsampling: .yuv420,
                                           codedSize: .init(width: width, height: height), identity: identity,
                                           colorProvenance: .init(container: color))
        let engine = VideoScopeEngine(configuration: config)
        let request = VideoScopeRequest(kinds: Set(VideoScopeKind.allCases), point: .init(x: 0.4, y: 0.6), columns: 8)
        let cpu = try await engine.computeVideoScopes(for: frame, request: request)
        let tap = try TappedMetalFrame(softwareFrame: frame, device: device)
        let gpu = try await engine.computeVideoScopes(for: tap, request: request)

        #expect(gpu.histogram?.luma.counts == cpu.histogram?.luma.counts)
        #expect(gpu.histogram?.red.counts == cpu.histogram?.red.counts)
        #expect(gpu.histogram?.green.counts == cpu.histogram?.green.counts)
        #expect(gpu.histogram?.blue.counts == cpu.histogram?.blue.counts)
        #expect(gpu.waveform?.counts == cpu.waveform?.counts)
        #expect(gpu.parade?.red.counts == cpu.parade?.red.counts)
        #expect(gpu.parade?.green.counts == cpu.parade?.green.counts)
        #expect(gpu.parade?.blue.counts == cpu.parade?.blue.counts)
        #expect(gpu.vectorscope?.counts == cpu.vectorscope?.counts)
        #expect(gpu.falseColor?.rgba8 == cpu.falseColor?.rgba8)
        #expect(gpu.pixelProbe?.rawYCbCr == cpu.pixelProbe?.rawYCbCr)
        let cpuNits = try #require(cpu.pixelProbe?.luminanceNits)
        let gpuNits = try #require(gpu.pixelProbe?.luminanceNits)
        #expect(abs(cpuNits - gpuNits) < 0.05)
    }

    @Test @MainActor func liveControllerScopesPreserveContainerProvenance() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("scopes_provenance.mkv", [
            "-f", "lavfi", "-i",
            "color=c=gray:size=64x48:rate=24:duration=0.25,format=yuv420p,"
                + "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=limited",
            "-pix_fmt", "yuv420p", "-color_primaries", "bt709", "-color_trc", "bt709",
            "-colorspace", "bt709", "-color_range", "tv", "-c:v", "ffv1"
        ])
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.videoScopes, .frameTap],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        ))
        try await controller.open(.file(url))
        defer { Task { await controller.close() } }
        controller.colorOverride = ColorOverride(transfer: .pq, range: .full)
        let scopeEngine = VideoScopeEngine(configuration: config)
        let result = try await controller.currentVideoScopes(request: .init(kinds: [.pixelProbe]), using: scopeEngine)
        #expect(result.colorProvenance.container?.transferFunction == "bt709")
        #expect(result.colorProvenance.container?.range == .limited)
        #expect(result.colorProvenance.effective.transferFunction == "smpte2084")
        #expect(result.colorProvenance.effective.range == .full)
        #expect(result.colorProvenance.override == controller.colorOverride)
        await controller.close()
    }
}
