import Foundation
import Metal
import Testing
@testable import PsychoFrame

struct HybridDecodeTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor func pausedReplacement() async throws {
        let url = try PCMClip.write(count: 20) { i, _, _ in 40 + i }
        defer { try? FileManager.default.removeItem(at: url) }
        let config = PsychoFrameConfiguration(enabledCapabilities: [.packetIndex, .gopRingBuffer, .dualSourceMetalTap],
                                              decoderPolicy: .hardwarePlayRawPause, audioOutputEnabled: false)
        let player = PsychoFrameController(configuration: config)
        let events = FrameEvents<TappedMetalFrame>()
        try await player.open(.file(url))
        _ = await player.waitForPacketIndex()
        try player.setMetalFrameTap { events.add($0) }
        await player.pause()
        let paused = try await events.wait { $0.decodePath == .softwareRaw }
        #expect(events.all.first?.decodePath == .hardware)
        #expect(paused.syncGenerationID == events.all.first?.syncGenerationID)
        _ = try await player.stepFrame(by: 6)
        let raw = try await events.wait { $0.decodePath == .softwareRaw && $0.frameIndex == 6 }
        let fast = try #require(events.all.first { $0.frameIndex == 6 })
        #expect(fast.isBiPlanar && fast.decodePath == .hardware)
        #expect(raw.requestID == fast.requestID && raw.syncGenerationID == fast.syncGenerationID)
        #expect(raw.decoderInstanceID == fast.decoderInstanceID && raw.pts.cmTime == fast.pts.cmTime)
        #expect(raw.softwareFrame?.identity == raw.identity)
        #expect(raw.provenance?.source.identity == raw.identity)
        #expect(raw.chromaUTexture != nil && raw.chromaVTexture != nil && !raw.isBiPlanar)
        #expect(raw.softwareFrame?.withRow(plane: 0, row: 0) { $0[0] } == 46)
        await player.close()
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor func supersededRefinements() async throws {
        let url = try PCMClip.write(count: 30) { i, _, _ in 40 + i }
        defer { try? FileManager.default.removeItem(at: url) }
        let config = PsychoFrameConfiguration(enabledCapabilities: [.packetIndex, .gopRingBuffer, .dualSourceMetalTap],
                                              decoderPolicy: .hardwarePlayRawPause, audioOutputEnabled: false)
        let budget = ResourceBudgetCoordinator(configuration: .init(cpuFrameBytes: 1 << 20, gpuTextureBytes: 1 << 20,
                                                                    decoderRetentionBytes: 1 << 20, cacheBytes: 0,
                                                                    maxInFlightRequests: 1))
        let player = PsychoFrameController(configuration: config, resourceBudgetCoordinator: budget)
        try await player.open(.file(url))
        _ = await player.waitForPacketIndex()
        let events = FrameEvents<TappedMetalFrame>()
        let release = DispatchSemaphore(value: 0)
        try player.setMetalFrameTap { frame in
            events.add(frame)
            if frame.decodePath == .hardware && frame.frameIndex == 2 {
                _ = release.wait(timeout: .now() + 5)
            }
        }
        _ = try await player.stepFrame(by: 2)
        let old = try await events.wait { $0.frameIndex == 2 }
        _ = try await player.stepFrame(by: 1)
        release.signal()
        let current = try await events.wait { $0.frameIndex == 3 && $0.decodePath == .softwareRaw }
        #expect(current.syncGenerationID != old.syncGenerationID)
        #expect(!events.all.contains { $0.requestID == old.requestID && $0.decodePath == .softwareRaw })
        // Hold admission inside an eviction callback so playback resumes during the next real extraction.
        let entered = FrameEvents<Bool>()
        let resume = DispatchSemaphore(value: 0)
        let reservation = await budget.reserve(.request) {
            entered.add(true)
            _ = resume.wait(timeout: .now() + 5)
        }
        try #require(reservation != nil)
        _ = try await player.stepFrame(by: 1)
        _ = try await entered.wait { $0 }
        let inflight = try #require(player.metalSession?.state.withLock { $0.task })
        let interrupted = try #require(events.all.last)
        await player.play()
        resume.signal()
        await inflight.value
        #expect(inflight.isCancelled)
        #expect(!events.all.contains { $0.requestID == interrupted.requestID && $0.decodePath == .softwareRaw })
        #expect(player.metalSession?.state.withLock { $0.task == nil } == true)
        await player.close()
    }
}
