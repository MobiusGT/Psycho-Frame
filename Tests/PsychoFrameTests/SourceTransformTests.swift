import CoreMedia
import Foundation
import PsychoFrame
import Testing

struct SourceTransformTests {
    @Test func rationalRetime() async throws {
        let edit = SourceTransform.assumeFPS(.fps25)
        let id = FrameIdentity(sourceID: UUID(), streamIndex: 1, normalizedTimelinePTS: .init(rawPTS: 24000, timebase: .init(1001, 24000)),
                               presentationIndex: 24000, decodePath: .hardware, transformRevision: 7,
                               timestampProvenance: .pts, timingConfidence: .exact)
        let timed = try edit.retime(id, ordinal: 24000)
        #expect(timed.transformedInterval?.lowerBound == RationalTime(rawPTS: 24000, timebase: .init(1, 25)))
        #expect(timed.transformedInterval?.upperBound == RationalTime(rawPTS: 24001, timebase: .init(1, 25)))
        #expect(timed.transformRevision == 8 && timed.decodePath == .hardware)
        #expect(timed.normalizedTimelinePTS == id.normalizedTimelinePTS)
        let url = try PCMClip.write(count: 10) { frame, _, _ in frame + 32 }
        defer { try? FileManager.default.removeItem(at: url) }
        let extractor = FrameExtractor(configuration: .init(source: .file(url), transform: edit))
        let results = try await extractor.extractBatch((0..<10).map { .init(target: .frameIndex($0)) })
        #expect(results.count == 10)
        for (i, result) in results.enumerated() {
            #expect(result.frame.identity.transformedOrdinal == i)
            #expect(result.frame.identity.transformedInterval?.lowerBound == RationalTime(rawPTS: Int64(i), timebase: .init(1, 25)))
            #expect(result.frame.withRow(plane: 0, row: 0) { $0[0] } == UInt8(i + 32))
        }
    }

    @Test func fieldRateDeinterlace() async throws {
        let url = try PCMClip.write(count: 5, interlaced: true) { frame, _, y in 40 + frame * 4 + y % 2 * 20 }
        defer { try? FileManager.default.removeItem(at: url) }
        let edit = SourceTransform.deinterlace(.init(mode: .sendField, parity: .tff))
        let extractor = FrameExtractor(configuration: .init(source: .file(url), transform: edit))
        let results = try await extractor.extractBatch((0..<10).map { .init(target: .frameIndex($0)) })
        #expect(results.count == 10)
        for (i, result) in results.enumerated() {
            #expect(result.frame.fieldOrder == .progressive)
            #expect(result.frame.identity.contributingSourceFrames.first?.field == (i.isMultiple(of: 2) ? .top : .bottom))
            #expect(result.provenance.processing.temporalTransform?.hasPrefix("bwdif") == true)
            #expect(result.provenance.source.identity == result.frame.identity)
            #expect(result.frame.identity.transformedInterval?.lowerBound.cmTime == CMTime(value: Int64(i * 1001), timescale: 60000))
        }
    }

    @Test func mixedCadenceAndFlavor() async throws {
        let url = try PCMClip.write(count: 15, interlaced: true) { frame, _, _ in 32 + frame * 8 }
        defer { try? FileManager.default.removeItem(at: url) }
        for policy in [MixedCadencePolicy.dejudder, .normalizeFPS(.fps25)] {
            let transform = SourceTransform.ivtc(.init(mixedCadence: policy))
            let extractor = FrameExtractor(configuration: .init(source: .file(url), transform: transform))
            let frames = try await extractor.extractBatch([.init(target: .frameIndex(1)), .init(target: .pts(.init(milliseconds: 0)))])
            #expect(frames.count == 2)
            #expect(frames.first?.provenance.precision.outputFormat == "yuv420p")
        }
        let pullup = SourceTransform.ivtc(.init(method: .pullup))
        let extractor = FrameExtractor(configuration: .init(source: .file(url), transform: pullup))
        let requests = [FrameExtractionRequest(target: .frameIndex(0))]
        if PsychoFrame.buildFlavor == .gpl {
            let result = try await extractor.extractBatch(requests)
            #expect(result.first?.provenance.processing.temporalTransform == "pullup")
        } else {
            await #expect(throws: FrameExtractionError.unavailable("pullup")) { try await extractor.extractBatch(requests) }
        }
    }

    @Test func cleanTenBitTelecine() async throws {
        // AA AB BC CC DD. A small patch holds the low-bit sentinel, the rest
        // separates film frames enough for independent 8-bit field analysis.
        let top = [0, 0, 1, 2, 3]
        let bottom = [0, 1, 2, 2, 3]
        let url = try PCMClip.write(count: 25, depth: 10, interlaced: true) { frame, x, y in
            let film = frame / 5 * 4 + (y.isMultiple(of: 2) ? top : bottom)[frame % 5]
            return x < 8 ? 513 + film * 2 : 101 + (film % 4) * 200
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let edit = SourceTransform.ivtc(.init(parity: .tff))
        #expect(try JSONDecoder().decode(SourceTransform.self, from: JSONEncoder().encode(edit)) == edit)
        let extractor = FrameExtractor(configuration: .init(source: .file(url), transform: edit))
        let results = try await extractor.extractBatch((0..<20).map { .init(target: .frameIndex($0)) })
        #expect(results.count == 20)
        for (i, result) in results.enumerated() {
            let frame = result.frame
            #expect(result.provenance.precision.outputFormat == "yuv420p10le")
            #expect(frame.planes[0].validBitDepth == 10)
            let low = try #require(frame.withRow(plane: 0, row: 10) { $0.load(as: UInt16.self) })
            #expect([513, 515, 517, 519].contains(Int(low) - (i / 4) * 8))
            #expect(frame.identity.transformedOrdinal == i)
            #expect(frame.identity.contributingSourceFrames.count == 2)
            #expect(result.provenance.processing.temporalTransform?.contains("fieldmatch=ppsrc=1") == true)
            let range = try #require(frame.identity.transformedInterval)
            #expect(range.lowerBound.cmTime == CMTime(value: Int64(i * 1001), timescale: 24000))
            #expect(range.upperBound.cmTime == CMTime(value: Int64((i + 1) * 1001), timescale: 24000))
        }
        let scan = try await extractor.scanVisualFeatures(workingHeight: 32)
        #expect(scan.signatures.count == 20)
    }
}
