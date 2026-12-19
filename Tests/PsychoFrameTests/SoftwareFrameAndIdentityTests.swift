import Foundation
import Synchronization
import Testing
@testable import PsychoFrame

struct SoftwareFrameAndIdentityTests {
    private var identity: FrameIdentity {
        let base = Rational(1, 90_000)
        let pts = RationalTime(rawPTS: 93_003, startPTS: 90_000, timebase: base)
        let end = RationalTime(rawPTS: 6_006, timebase: base)
        return FrameIdentity(sourceID: UUID(), sourceRevision: 12, streamIndex: 2, bdmvSegmentOccurrence: 3,
                             originalPTS: pts, originalDTS: .init(rawPTS: 90_000, timebase: base),
                             originalDuration: .init(rawPTS: 3_003, timebase: base), normalizedTimelinePTS: pts,
                             transformedInterval: pts...end, presentationIndex: 1, transformedOrdinal: 2,
                             decoderInstanceID: UUID(), syncGenerationID: 9, requestID: UUID(),
                             decodePath: .offClockSoftware, transformRevision: 5,
                             contributingSourceFrames: [.init(sourceOrdinal: 1, field: .top)],
                             timestampProvenance: .pts, timingConfidence: .exact)
    }

    @Test func provenanceRoundTrip() throws {
        let original = identity
        #expect(try JSONDecoder().decode(FrameIdentity.self, from: JSONEncoder().encode(original)) == original)
        let report = ProcessingProvenance(
            source: .init(streamID: "2", fingerprint: "test", identity: original),
            decode: .init(path: .offClockSoftware, pixelFormat: "yuv420p10le", bitDepth: 10, av1FilmGrainApplied: false),
            color: .init(container: .init(primaries: "bt2020"), override: .init(transfer: .hlg)),
            processing: .init(resize: .init(width: 32, height: 32), resizeKernel: "point"),
            precision: .init(intermediateFormat: "rgba32f", outputFormat: "rgb16"),
            environment: .init(renderer: "CPU"),
            result: .init(allPlaneChecksums: ["sha256": "example"], warnings: ["test"], measurementDomain: .linearRGB))
        let decoded = try JSONDecoder().decode(ProcessingProvenance.self, from: JSONEncoder().encode(report))
        #expect(decoded == report)
        #expect(decoded.color.effective.isHLG && decoded.source.identity.originalPTS?.normalizedPTS == 3_003)
    }

    @Test func allPlaneDigest() throws {
        func picture(_ cb: UInt8, _ cr: UInt8, _ padding: UInt8) throws -> SoftwareVideoFrame {
            let data = Data([3, 4, padding, 1, 2, padding, cb, padding, cr])
            let planes = try [
                SoftwarePlaneDescriptor(width: 2, height: 2, bytesPerRow: -3, bitDepth: 8, byteOffset: 3),
                SoftwarePlaneDescriptor(width: 1, height: 1, bytesPerRow: 2, bitDepth: 8, byteOffset: 6),
                SoftwarePlaneDescriptor(width: 1, height: 1, bytesPerRow: 2, bitDepth: 8, byteOffset: 8)
            ]
            return try SoftwareVideoFrame(data: data, planes: planes, chromaSubsampling: .yuv420,
                                          codedSize: .init(width: 2, height: 2), identity: identity, colorProvenance: .init())
        }
        let frame = try picture(5, 6, 0)
        // Independent shasum -a 256 of the six consecutive bytes 01...06.
        #expect(frame.allPlaneChecksum() == "7192385c3c0605de55bb9476ce1d90748190ecb32a8eed7f5207b30cf6a1fe89")
        #expect(try picture(5, 6, 255).allPlaneSHA256() == frame.allPlaneSHA256())
        #expect(try picture(4, 6, 0).allPlaneSHA256() != frame.allPlaneSHA256())
        #expect(try picture(5, 7, 0).allPlaneSHA256() != frame.allPlaneSHA256())
        #expect(frame.withRow(plane: 0, row: 0) { Array($0) } == [1, 2])
    }

    @Test func biPlanarTenBit() throws {
        let planes = try [
            SoftwarePlaneDescriptor(width: 1, height: 1, bytesPerRow: 2, bitDepth: 16, validBitDepth: 10, bitAlignment: .msb),
            SoftwarePlaneDescriptor(width: 1, height: 1, bytesPerRow: 4, bitDepth: 16, validBitDepth: 10,
                                    bitAlignment: .msb, byteOffset: 2, components: 2)
        ]
        func frame(_ count: Int) throws -> SoftwareVideoFrame {
            try SoftwareVideoFrame(data: Data(count: count), planes: planes, chromaSubsampling: .yuv420,
                                   codedSize: .init(width: 1, height: 1), identity: identity, colorProvenance: .init())
        }
        #expect(try frame(6).isBiPlanar)
        #expect(throws: PixelBufferError.insufficientStorage) { try frame(5) }
    }

    @Test func capabilityGates() {
        let config = PsychoFrameConfiguration(enabledCapabilities: [.frameTap])
        #expect(CapabilityReport(.frameTap).state == .compiled)
        #expect(CapabilityReport(.frameTap, machineAvailable: true).state == .availableOnMachine)
        #expect(CapabilityReport(.frameTap, machineAvailable: true, sourceSupported: true).state == .supportedForSource)
        #expect(CapabilityReport(.videoTSCatalog, buildFlavor: .lgpl).state == .unavailable(reason: .buildFlavorExcludesGPL))
        func status(_ enabled: PsychoFrameConfiguration, active: Bool = false,
                    limitation: CapabilityStatusReason? = nil) -> CapabilityAvailabilityState {
            CapabilityReport(.frameTap, machineAvailable: true, sourceSupported: true,
                             configuration: enabled, active: active, limitation: limitation).state
        }
        #expect(status(.default) == .unavailable(reason: .disabledByConfiguration))
        #expect(status(config) == .enabledByHost)
        #expect(status(config, active: true) == .active)
        #expect(status(config, active: true, limitation: .rendererUnavailable) == .reducedFunctionality(reason: .rendererUnavailable))
    }

    @Test func dual4KPressure() async throws {
        let bytes = 3840 * 2160 * 16
        #expect(bytes == 132_710_400)
        #expect(PsychoFrameConfiguration.default.resourceBudget == nil)
        let limits = ResourceBudgetConfiguration(cpuFrameBytes: bytes, gpuTextureBytes: 2 * bytes,
                                                 decoderRetentionBytes: bytes, cacheBytes: bytes,
                                                 maxInFlightRequests: 1, totalBytes: 2 * bytes)
        let budget = ResourceBudgetCoordinator(configuration: limits)
        let log = Mutex<[Int]>([])
        _ = await budget.reserve(.decoderRetention, units: bytes / 2) { log.withLock { $0.append(3) } }
        _ = await budget.reserve(.cache, units: bytes / 4) { log.withLock { $0.append(1) } }
        _ = await budget.reserve(.cache, units: bytes / 4) { log.withLock { $0.append(2) } }
        let first = try #require(await budget.reserve(.gpuTexture, units: bytes))
        #expect(await budget.reserve(.gpuTexture, units: bytes + 1) == nil)
        #expect(log.withLock { $0 }.isEmpty)
        let second = try #require(await budget.reserve(.gpuTexture, units: bytes))
        #expect(log.withLock { $0 } == [1, 2, 3])
        #expect(await budget.snapshot().totalBytes == 265_420_800)
        let request = try #require(await budget.reserve(.request))
        #expect(await budget.reserve(.request) == nil)
        for token in [first, second, request] { await budget.release(token) }
        _ = await budget.reserve(.cache, units: 1) { log.withLock { $0.append(4) } }
        await budget.handleMemoryPressure()
        let snapshot = await budget.snapshot()
        #expect(snapshot.totalBytes == 0 && snapshot.inFlightRequests == 0)
        #expect(log.withLock { $0 } == [1, 2, 3, 4])
    }
}
