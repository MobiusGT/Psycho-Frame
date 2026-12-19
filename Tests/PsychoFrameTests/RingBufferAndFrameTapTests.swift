import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
@testable import PsychoFrame
import ReelEngine
import Testing

@Suite @MainActor struct RingBufferAndFrameTapTests {
    @Test func ringBufferSteppingUnder5msNeighborhoodAndEviction() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("step_test.mp4", [
            "-f", "lavfi", "-i", "testsrc2=size=192x128:rate=30:duration=2",
            "-c:v", "libx264", "-bf", "2", "-g", "30", "-video_track_timescale", "90000"
        ])

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.packetIndex, .gopRingBuffer, .zeroCopyYCbCrFrameTap],
            audioOutputEnabled: false,
            gopRingBufferMaxFrames: 12,
            gopRingBufferMaxBytes: 64 * 1024 * 1024
        ))

        try await controller.open(.file(url))
        _ = try #require(await controller.waitForPacketIndex())
        #expect(controller.currentFrameIndex == 0)
        #expect(controller.gopRingBufferStats?.frameCount == 1)

        // First step triggers a window refill around frame 1.
        let frame1 = try #require(try await controller.stepFrame(by: 1))
        #expect(controller.currentFrameIndex == 1)
        let statsAfterRefill = try #require(controller.gopRingBufferStats)
        #expect(statsAfterRefill.frameCount > 1)
        #expect(statsAfterRefill.frameCount <= 12)
        #expect(statsAfterRefill.byteCount > 0)
        #expect(statsAfterRefill.byteCount <= 64 * 1024 * 1024)

        // Rocking inside buffered GOP must hit ring buffer without refilling and stay <5 ms median.
        let clock = ContinuousClock()
        let burstSteps: [(delta: Int, expectedIndex: Int)] = [
            (1, 2), (1, 3), (1, 4), (-1, 3), (-1, 2), (-1, 1), (1, 2)
        ]
        var burstDurations: [Duration] = []
        var frame2: TappedVideoFrame?
        var frame3: TappedVideoFrame?
        var backTo2: TappedVideoFrame?
        for step in burstSteps {
            let start = clock.now
            let landed = try #require(try await controller.stepFrame(by: step.delta))
            let elapsed = clock.now - start
            burstDurations.append(elapsed)
            #expect(controller.currentFrameIndex == step.expectedIndex)
            #expect(elapsed < .milliseconds(50), "Cached step by \(step.delta) stalled for \(elapsed)")
            if step.expectedIndex == 2 && frame2 == nil { frame2 = landed }
            if step.expectedIndex == 3 && frame3 == nil { frame3 = landed }
            if step.delta == -1 && step.expectedIndex == 2 { backTo2 = landed }
        }
        #expect(controller.gopRingBufferStats == statsAfterRefill, "Cached steps must not trigger a ring-buffer refill")
        let sortedBurst = burstDurations.sorted()
        let medianBurst = sortedBurst[sortedBurst.count / 2]
        #expect(medianBurst < .milliseconds(5), "Median cached GOP step took \(medianBurst) (all: \(burstDurations))")

        let firstFrame2 = try #require(frame2)
        let firstFrame3 = try #require(frame3)
        let repeatedFrame2 = try #require(backTo2)
        #expect(repeatedFrame2.pts == firstFrame2.pts)
        #expect(repeatedFrame2.lumaChecksum() == firstFrame2.lumaChecksum())
        #expect(frame1.lumaChecksum() != firstFrame2.lumaChecksum())
        #expect(firstFrame2.lumaChecksum() != firstFrame3.lumaChecksum())

        // 5-frame neighborhood (radius 2 around frame 2 -> frames 0, 1, 2, 3, 4).
        let strip = await controller.bufferedFrames(around: firstFrame2.pts, radius: 2)
        #expect(strip.count == 5)
        for i in 1..<strip.count {
            #expect(strip[i].pts.rawPTS > strip[i - 1].pts.rawPTS)
        }
        #expect(strip[2].pts == firstFrame2.pts)

        // Verify zero-copy Metal texture cache binding on neighborhood frames.
        let device = try #require(MTLCreateSystemDefaultDevice())
        var cache: CVMetalTextureCache?
        #expect(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess)
        let textureCache = try #require(cache)
        for item in strip {
            let bound = item.pixelBuffer.withUnsafeBuffer { buffer -> Bool in
                guard CVPixelBufferGetIOSurface(buffer) != nil, CVPixelBufferGetPlaneCount(buffer) >= 2 else { return false }
                var yTex: CVMetalTexture?
                var uvTex: CVMetalTexture?
                let s0 = CVMetalTextureCacheCreateTextureFromImage(
                    nil, textureCache, buffer, nil, .r8Unorm,
                    CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0), 0, &yTex
                )
                let s1 = CVMetalTextureCacheCreateTextureFromImage(
                    nil, textureCache, buffer, nil, .rg8Unorm,
                    CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1), 1, &uvTex
                )
                return s0 == kCVReturnSuccess && s1 == kCVReturnSuccess
                    && yTex.flatMap(CVMetalTextureGetTexture) != nil
                    && uvTex.flatMap(CVMetalTextureGetTexture) != nil
            }
            #expect(bound)
        }

        // Stepping past buffer bounds refills cleanly around the target frame (frame 25).
        let frame25 = try #require(try await controller.stepFrame(by: 23))
        #expect(controller.currentFrameIndex == 25)
        let statsAfterSecondRefill = try #require(controller.gopRingBufferStats)
        var postRefillDurations: [Duration] = []
        var frame24: TappedVideoFrame?
        for (delta, expectedIndex) in [(-1, 24), (-1, 23), (1, 24), (1, 25), (-1, 24)] {
            let start = clock.now
            let landed = try #require(try await controller.stepFrame(by: delta))
            let elapsed = clock.now - start
            postRefillDurations.append(elapsed)
            #expect(controller.currentFrameIndex == expectedIndex)
            #expect(elapsed < .milliseconds(50), "Post-refill cached step by \(delta) stalled for \(elapsed)")
            if expectedIndex == 24 && frame24 == nil { frame24 = landed }
        }
        #expect(controller.gopRingBufferStats == statsAfterSecondRefill)
        let sortedPostRefill = postRefillDurations.sorted()
        let medianPostRefill = sortedPostRefill[sortedPostRefill.count / 2]
        #expect(medianPostRefill < .milliseconds(5), "Median post-refill cached step took \(medianPostRefill) (all: \(postRefillDurations))")
        #expect(try #require(frame24).pts.rawPTS < frame25.pts.rawPTS)

        // Memory pressure warning shrinks buffer; critical evicts completely.
        let beforeWarning = try #require(controller.gopRingBufferStats)
        controller.simulateMemoryPressureForTesting(.warning)
        let afterWarning = try #require(controller.gopRingBufferStats)
        #expect(afterWarning.frameCount <= beforeWarning.frameCount / 2)
        controller.simulateMemoryPressureForTesting(.critical)
        #expect(controller.gopRingBufferStats?.frameCount == 0)
        #expect(controller.gopRingBufferStats?.byteCount == 0)

        // Refill again, then verify Pause -> Play evicts ring buffer to zero footprint.
        _ = try await controller.stepFrame(by: 1)
        #expect((controller.gopRingBufferStats?.frameCount ?? 0) > 0)
        await controller.play()
        #expect(controller.gopRingBufferStats?.frameCount == 0)
        #expect(controller.gopRingBufferStats?.byteCount == 0)
        await controller.pause()
        await controller.close()
    }

    @Test func ringBufferEnforcesStrictByteCapAndDisabledZeroCost() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("cap_test.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=256x256:rate=24:duration=1",
            "-c:v", "ffv1", "-pix_fmt", "yuv420p"
        ])

        // Disabled path allocates zero ring buffer and returns nil/empty.
        let disabled = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        try await disabled.open(.file(url))
        #expect(disabled.gopRingBufferStats == nil)
        #expect(await disabled.currentFrameSnapshot() == nil)
        #expect(await disabled.bufferedFrames(radius: 2).isEmpty)
        await disabled.close()

        // Measure one frame's real IOSurface byte size, then cap at 3.5 frames of bytes.
        let probePlayer = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTap],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        ))
        try await probePlayer.open(.file(url))
        let oneFrame = try #require(await probePlayer.currentFrameSnapshot())
        let singleFrameBytes = GOPRingBuffer.byteSize(of: oneFrame.pixelBuffer)
        await probePlayer.close()
        #expect(singleFrameBytes > 0)

        let byteCap = singleFrameBytes * 3 + singleFrameBytes / 2
        let capped = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.packetIndex, .gopRingBuffer],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false,
            gopRingBufferMaxFrames: 24,
            gopRingBufferMaxBytes: byteCap
        ))
        try await capped.open(.file(url))
        _ = try await capped.stepFrame(by: 4)
        let stats = try #require(capped.gopRingBufferStats)
        #expect(stats.frameCount <= 3)
        #expect(stats.byteCount <= byteCap)
        await capped.close()
    }

    @Test func lazyBGRAMatrixAndRangeOverridesAndDeterministicLumaChecksum() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        // Synthetic solid patch: left half saturated green (Y=128, Cb=40, Cr=40) to strongly distinguish
        // BT.601 vs BT.709, right half neutral limited black (Y=16, Cb=128, Cr=128) to distinguish limited vs full.
        // Note: geq evaluates W per plane, so W/2 splits both luma and 4:2:0 subsampled chroma at the exact midpoint.
        let url = try await fixtures.make("color_override.mkv", [
            "-f", "lavfi", "-i",
            "nullsrc=size=128x64:rate=24:duration=0.25,format=yuv420p,"
                + "geq=lum='if(lt(X,W/2),128,16)':cb='if(lt(X,W/2),40,128)':cr='if(lt(X,W/2),40,128)',"
                + "setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=limited",
            "-pix_fmt", "yuv420p", "-color_range", "tv", "-colorspace", "bt709",
            "-color_primaries", "bt709", "-color_trc", "bt709", "-c:v", "ffv1"
        ])

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTap, .pipelineTelemetry, .headlessLumaFrameChecksum],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        ))
        try await controller.open(.file(url))

        // Baseline BT.709 limited.
        controller.colorOverride = ColorOverride(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited)
        let snap709Limited = try #require(await controller.currentFrameSnapshot())
        #expect(snap709Limited.effectiveColorMetadata.yCbCrMatrix == "bt709")
        #expect(snap709Limited.effectiveColorMetadata.range == .limited)
        #expect(controller.activePipelineInfo?.colorSpaceSummary.contains("bt709") == true)

        let bgra709Limited = try snap709Limited.makeBGRA()
        let img709Limited = try snap709Limited.makeCGImage()
        #expect(img709Limited.width == 128 && img709Limited.height == 64)
        let left709 = Self.readBGRA(bgra709Limited, x: 32, y: 32)
        let rightLimited = Self.readBGRA(bgra709Limited, x: 96, y: 32)

        // Override to BT.601 limited: green channel must differ significantly from BT.709 on saturated Cb=50/Cr=200.
        controller.colorOverride = ColorOverride(primaries: .smpte170m, transfer: .smpte170m, matrix: .bt601, range: .limited)
        let snap601Limited = try #require(await controller.currentFrameSnapshot())
        #expect(snap601Limited.effectiveColorMetadata.yCbCrMatrix == "smpte170m")
        #expect(controller.activePipelineInfo?.colorSpaceSummary.contains("smpte170m") == true)
        let bgra601Limited = try snap601Limited.makeBGRA()
        let left601 = Self.readBGRA(bgra601Limited, x: 32, y: 32)
        #expect(abs(Int(left709.g) - Int(left601.g)) >= 15, "Expected BT.601 vs BT.709 green shift, got 709=\(left709) 601=\(left601)")
        #expect(left709.a == 255 && left601.a == 255)

        // Override to BT.709 full range: Y=16 black must lift from ~0 (limited) to ~16 (full).
        controller.colorOverride = ColorOverride(matrix: .bt709, range: .full)
        let snap709Full = try #require(await controller.currentFrameSnapshot())
        #expect(snap709Full.effectiveColorMetadata.range == .full)
        let bgra709Full = try snap709Full.makeBGRA()
        let img709Full = try snap709Full.makeCGImage()
        #expect(img709Full.width == 128 && img709Full.height == 64)
        let rightFull = Self.readBGRA(bgra709Full, x: 96, y: 32)
        #expect(rightLimited.r <= 2 && rightLimited.g <= 2 && rightLimited.b <= 2, "Expected near-black in limited range, got \(rightLimited)")
        #expect(rightFull.r >= 13 && rightFull.r <= 19, "Expected lifted Y=16 gray in full range, got \(rightFull)")

        controller.colorOverride = ColorOverride(transfer: .gamma22)
        let gammaFrame = try #require(await controller.currentFrameSnapshot())
        let gammaBuffer = try gammaFrame.makeBGRA()
        let gamma = CVBufferCopyAttachment(gammaBuffer, kCVImageBufferGammaLevelKey, nil) as? NSNumber
        let level = try #require(gamma?.doubleValue)
        #expect(abs(level - 2.2) < 0.000_001)

        // Deterministic luma checksum repeatability (and independence from color override).
        let checksumA = snap709Limited.lumaChecksum()
        let checksumB = snap601Limited.lumaChecksum()
        #expect(checksumA != 0)
        #expect(checksumA == checksumB)
        await controller.close()

        // Re-opening yields the exact same deterministic luma checksum.
        try await controller.open(.file(url))
        let reopened = try #require(await controller.currentFrameSnapshot())
        #expect(reopened.lumaChecksum() == checksumA)
        await controller.close()

        // Stride-padding invariance: two CVPixelBuffers with different bytesPerRow and dirty padding bytes
        // must produce identical lumaChecksum() values.
        let bufSmallStride = try Self.makeSyntheticLumaBuffer(width: 30, height: 16, alignment: 32, paddingByte: 0x11)
        let bufLargeStride = try Self.makeSyntheticLumaBuffer(width: 30, height: 16, alignment: 128, paddingByte: 0xEE)
        #expect(CVPixelBufferGetBytesPerRowOfPlane(bufSmallStride, 0) != CVPixelBufferGetBytesPerRowOfPlane(bufLargeStride, 0))
        #expect(PsychoFrameTools.lumaChecksum(of: bufSmallStride) == PsychoFrameTools.lumaChecksum(of: bufLargeStride))
    }

    private static func readBGRA(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return (0, 0, 0, 0) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.advanced(by: y * stride + x * 4).assumingMemoryBound(to: UInt8.self)
        return (r: ptr[2], g: ptr[1], b: ptr[0], a: ptr[3])
    }

    private static func makeSyntheticLumaBuffer(width: Int, height: Int, alignment: Int, paddingByte: UInt8) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferBytesPerRowAlignmentKey: alignment,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &created
        )
        let buffer = try #require(status == kCVReturnSuccess ? created : nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            let rowPtr = base.advanced(by: row * stride)
            for col in 0..<stride {
                rowPtr[col] = col < width ? UInt8((row * 17 + col * 3) & 0xFF) : paddingByte
            }
        }
        return buffer
    }
}
