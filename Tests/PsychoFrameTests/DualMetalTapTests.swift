import CoreVideo
import CReelDeps
import Foundation
import Metal
import Testing
@testable import PsychoFrame

func testIdentity(_ token: ComparisonSyncToken, decoder: UUID, path: ActiveDecodePath) -> FrameIdentity {
    .init(sourceID: UUID(), sourceRevision: 3, streamIndex: 2, bdmvSegmentOccurrence: 4,
          originalPTS: .init(milliseconds: 125), originalDuration: .init(milliseconds: 40),
          normalizedTimelinePTS: .init(milliseconds: 80), presentationIndex: 2, transformedOrdinal: 2,
          decoderInstanceID: decoder, syncGenerationID: token.syncGenerationID, requestID: token.requestID,
          decodePath: path, timestampProvenance: .pts, timingConfidence: .exact)
}

func hardwareFixture(_ device: any MTLDevice, identity: FrameIdentity, ten: Bool = false) throws -> TappedMetalFrame {
    var cv: CVPixelBuffer?
    let attrs = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
    let format = ten ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    try #require(CVPixelBufferCreate(nil, 64, 32, format, attrs, &cv) == kCVReturnSuccess)
    var cache: CVMetalTextureCache?
    try #require(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess)
    return try TappedMetalFrame(pixelBuffer: #require(cv), cache: #require(cache), identity: identity,
                                colorProvenance: .init(container: .init(bitDepth: ten ? 10 : 8),
                                                       override: .init(matrix: .bt709, range: .limited)))
}

struct DualMetalTapTests {
    @Test @MainActor func disabled() {
        let player = PsychoFrameController()
        #expect(throws: (any Error).self) { try player.setMetalFrameTap { _ in } }
        #expect(player.metalSession == nil)
        #expect(player.metalTap == nil)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil), arguments: [false, true])
    func nativeSurface(ten: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let id = testIdentity(.init(syncGenerationID: 12), decoder: UUID(), path: .hardware)
        let frame = try hardwareFixture(device, identity: id, ten: ten)
        #expect(frame.identity == id)
        #expect(frame.isBiPlanar && frame.softwareFrame == nil)
        #expect(frame.lumaTexture.pixelFormat == (ten ? .r16Unorm : .r8Unorm))
        #expect(frame.chromaTexture?.pixelFormat == (ten ? .rg16Unorm : .rg8Unorm))
        #expect(frame.chromaTexture?.width == 32)
        #expect(frame.chromaUTexture == nil && frame.chromaVTexture == nil)
        #expect(frame.bitDepth == (ten ? 16 : 8))
        #expect(frame.validBitDepth == (ten ? 10 : 8))
        #expect(frame.bitAlignment == .msb && frame.chromaSubsampling == .yuv420)
        #expect(frame.colorProvenance.effective.yCbCrMatrix == "bt709")
        #expect(frame.sourceID == id.sourceID && frame.requestID == id.requestID)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil), arguments: [ChromaSubsampling.yuv420, .yuv422, .yuv444])
    func nativePlanes(sampling: ChromaSubsampling) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let pointer = try #require(av_dovi_metadata_alloc(nil))
        defer { av_free(pointer) }
        let dv = DolbyVisionMetadata(copying: pointer)
        let raw = try metricFixture(513, depth: 10, sampling: sampling, dolbyVision: dv)
        let frame = try TappedMetalFrame(softwareFrame: raw, device: device)
        #expect(!frame.isBiPlanar && frame.chromaTexture == nil)
        #expect(frame.chromaUTexture?.width == (sampling == .yuv444 ? 8 : 4))
        #expect(frame.chromaVTexture?.height == (sampling == .yuv420 ? 4 : 8))
        #expect(frame.bitAlignment == .lsb && frame.validBitDepth == 10 && frame.bitDepth == 16)
        #expect(frame.chromaSubsampling == sampling)
        #expect(frame.dolbyVision == dv)
        #expect(frame.softwareFrame?.allPlaneSHA256() == raw.allPlaneSHA256())
        var words = [UInt16](repeating: 0, count: 64)
        frame.lumaTexture.getBytes(&words, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 8, 8), mipmapLevel: 0)
        #expect(words.allSatisfy { $0 == 513 })
    }
}
