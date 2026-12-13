import CoreMedia
import CoreVideo
import Foundation
import Metal
@testable import PsychoFrame
import ReelEngine
import Synchronization
import Testing

@Suite @MainActor struct RawVideoTests {
    private func player() -> PsychoFrameController {
        PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTelemetry, .pipelineTelemetry],
            decoderPolicy: .forceSoftwareRaw, audioOutputEnabled: false
        ))
    }

    @Test func interlacedFieldsAndColorReachTheRendererIntact() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.interlaced()
        let controller = player()
        let first = Mutex<FrameMetadata?>(nil)
        controller.setFrameMetadataHandler { metadata in first.withLock { if $0 == nil { $0 = metadata } } }
        let info = try await controller.open(.file(url))
        #expect(info.videoDecoder == .software)
        let frame = try #require(await controller.engine?.lastLandedFrame())
        let metadata = try #require(first.withLock { $0 })
        #expect(metadata.pts.rawPTS == 129_600)
        #expect(metadata.pts.normalizedPTS == 0)
        #expect(metadata.pts.rawCMTime == frame.presentationTime)
        #expect(metadata.duration?.rawPTS == 3_600)
        #expect(metadata.interlaced)
        #expect(metadata.topFieldFirst)
        #expect(metadata.repeatPict == 0)
        #expect(metadata.isKeyframe)
        #expect(metadata.pictureType == "I")
        #expect(metadata.color.primaries == "bt709")
        #expect(metadata.color.transferFunction == "bt709")
        #expect(metadata.color.yCbCrMatrix == "bt709")
        #expect(metadata.color.chromaLocation == "left")
        #expect(metadata.color.bitDepth == 8)
        #expect(metadata.color.range == .limited)
        #expect(Deinterlacer.fieldOrder(of: frame, stream: .progressive) == .topFirst)
        let rows = frame.pixelBuffer.withUnsafeBuffer { buffer -> [UInt8] in
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            return (0..<4).map { y.load(fromByteOffset: $0 * stride, as: UInt8.self) }
        }
        #expect(rows == [32, 210, 32, 210])
        let pipeline = try #require(controller.activePipelineInfo)
        #expect(pipeline.decoderName == "mpeg2video")
        #expect(!pipeline.isHardwareAccelerated)
        #expect(pipeline.codedSize == VideoSize(width: 128, height: 128))
        #expect(pipeline.colorSpaceSummary.contains("bt709"))
        #expect(pipeline.droppedFrames == 0)
        #expect(pipeline.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        await controller.close()
        #expect(controller.latestFrameMetadata == nil)
        #expect(controller.activePipelineInfo == nil)
    }

    @Test func fullRangeH264PreservesBlackAndWhiteCodes() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("full.mp4", [
            "-f", "lavfi", "-i", "nullsrc=size=160x128:rate=24:duration=0.75,format=yuv420p,"
                + "geq=lum='if(lt(X,80),12,249)':cb=171:cr=155,setparams=range=pc",
            "-c:v", "libx264", "-qp", "0", "-color_range", "pc"
        ])
        let controller = player()
        try await controller.open(.file(url))
        let frame = try #require(await controller.engine?.lastLandedFrame())
        #expect(frame.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let values = frame.pixelBuffer.withUnsafeBuffer { buffer -> [UInt8] in
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
            return [y.load(as: UInt8.self), y.load(fromByteOffset: 120, as: UInt8.self)]
        }
        #expect(values == [12, 249])
        await controller.close()
    }

    @Test func proResPreserves422Chroma() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("native.mov", [
            "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=24:duration=0.5",
            "-c:v", "prores_ks", "-profile:v", "3", "-pix_fmt", "yuv422p10le"
        ])
        let controller = player()
        try await controller.open(.file(url))
        let info = try #require(controller.activePipelineInfo)
        #expect(info.decoderName == "prores")
        #expect(info.pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        #expect(controller.latestFrameMetadata?.color.bitDepth == 10)
        await controller.close()
    }

    @Test(arguments: [
        ("yuv420p", "tv", "420v"), ("yuv420p", "pc", "420f"),
        ("yuv420p10le", "tv", "x420"), ("yuv420p10le", "pc", "xf20"),
        ("yuv422p", "tv", "422v"), ("yuv422p10le", "tv", "x422"),
        ("yuv444p", "tv", "444v"), ("yuv444p10le", "tv", "x444"),
        ("yuv422p", "pc", "422f"), ("yuv422p10le", "pc", "xf22"),
        ("yuv444p", "pc", "444f"), ("yuv444p10le", "pc", "xf44"),
        ("yuv422p12le", "tv", "sv22"), ("yuv444p12le", "tv", "sv44")
    ])
    func nativePlanesAreMetalTextures(_ pixelFormat: String, _ range: String, _ expected: String) async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("planes.mkv", [
            "-f", "lavfi", "-i", "nullsrc=size=128x96:rate=24:duration=0.5,format=\(pixelFormat),geq=lum=119:cb=138:cr=107,setparams=range=\(range)",
            "-pix_fmt", pixelFormat, "-color_range", range, "-c:v", "ffv1"
        ])
        let controller = player()
        try await controller.open(.file(url))
        let frame = try #require(await controller.engine?.lastLandedFrame())
        let metadata = try #require(controller.latestFrameMetadata)
        let depth = pixelFormat.contains("12") ? 12 : pixelFormat.contains("10") ? 10 : 8
        #expect(metadata.color.bitDepth == depth)
        #expect(metadata.color.range == (range == "pc" ? .full : .limited))
        let fourCC = expected.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        #expect(frame.pixelFormat == fourCC)
        #expect(controller.activePipelineInfo?.pixelFormat == fourCC)
        let samples = frame.pixelBuffer.withUnsafeBuffer { buffer -> [Int] in
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return [] }
            func read(_ plane: UnsafeMutableRawPointer, _ offset: Int = 0) -> Int {
                if depth == 8 { return Int(plane.load(fromByteOffset: offset, as: UInt8.self)) }
                return Int(plane.load(fromByteOffset: offset * 2, as: UInt16.self)) >> (16 - depth)
            }
            return [read(y), read(uv), read(uv, 1)]
        }
        #expect(samples == [119, 138, 107])
        let device = try #require(MTLCreateSystemDefaultDevice())
        var cache: CVMetalTextureCache?
        let result = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        #expect(result == kCVReturnSuccess)
        let textures = try #require(cache)
        let compatible = frame.pixelBuffer.withUnsafeBuffer { buffer in
            guard CVPixelBufferGetIOSurface(buffer) != nil, CVPixelBufferGetPlaneCount(buffer) == 2 else { return false }
            let formats: [MTLPixelFormat] = depth > 8 ? [.r16Unorm, .rg16Unorm] : [.r8Unorm, .rg8Unorm]
            for plane in 0..<2 {
                var texture: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(
                    nil, textures, buffer, nil, formats[plane], CVPixelBufferGetWidthOfPlane(buffer, plane),
                    CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture
                )
                guard status == kCVReturnSuccess, let texture, CVMetalTextureGetTexture(texture) != nil else { return false }
            }
            return true
        }
        #expect(compatible)
        await controller.close()
    }
}
