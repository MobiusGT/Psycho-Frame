import CReelDeps
import Foundation
import Testing
@testable import PsychoFrame

struct PCMExtractionTests {
    @Test(arguments: [44_100, 48_000])
    func nativeAndMixed(rate: Int) async throws {
        let samples: [Int16] = (0..<rate).flatMap { index -> [Int16] in
            let value = Int16((16384 * sin(2 * Double.pi * 997 * Double(index) / Double(rate))).rounded())
            return [value, index == 0 ? 8192 : 0]
        }
        let url = try fixture(wave(samples, rate: rate, channels: 2), ext: "wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let request = PCMExtractionRequest(source: .file(url), targetSampleRate: rate, chunkFrameCount: 251)
        let pcm = try await PsychoFrameTools.extractPCM(request)
        let peaks = try await PsychoFrameTools.extractWaveformPeaks(from: .file(url), bucketCount: 13)
        #expect(pcm.actualStartTime == peaks.startTime)
        #expect(pcm.frameCount == rate)
        #expect(pcm.channelCount == 2)
        #expect(pcm.timingProvenance.hasExactBoundaries)
        #expect(pcm.timingProvenance.channelLayout == ["FL", "FR"])
        let expected = samples.map { Float($0) / 32768 }
        #expect(pcm.samples == .float32(expected))
        var streamed: [Float] = []
        for try await chunk in PsychoFrameTools.streamPCM(request) {
            #expect(chunk.sampleIndex == streamed.count / 2)
            #expect(chunk.frameCount <= 251)
            #expect(abs(chunk.startTime.cmTime.seconds - Double(chunk.sampleIndex) / Double(rate)) < 1e-10)
            streamed += chunk.samples.floats
        }
        #expect(streamed == expected)
        let integers = try await PsychoFrameTools.extractPCM(.init(source: .file(url), targetSampleRate: rate, sampleFormat: .int16))
        #expect(integers.samples == .int16(samples))
        let mono = try await PsychoFrameTools.extractPCM(.init(source: .file(url), targetSampleRate: rate, channelLayout: .mono))
        #expect(mono.samples.floats == (0..<rate).map { (expected[$0 * 2] + expected[$0 * 2 + 1]) / 2 })
        let probe = try await PsychoFrameTools.extractAudioProbe(source: .file(url), at: 0.25, duration: 0.5)
        #expect(probe.sampleRate == 12_000)
        #expect(probe.samples.count == 6000)
        #expect(probe.actualStartSeconds == 0.25)
        let direct = try PsychoFrameTools.inspectAudio(pcm)
        let file = try await PsychoFrameTools.inspectAudio(request)
        #expect(file.loudness.integratedLUFS == direct.loudness.integratedLUFS)
        #expect(file.channels[0].truePeakDBTP == direct.channels[0].truePeakDBTP)
    }

    @Test func resamplerDrainAndFractionalRange() async throws {
        let url = try fixture(wave([Int16](repeating: 8192, count: 44_100), rate: 44_100, channels: 1), ext: "wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let request = PCMExtractionRequest(source: .file(url), targetSampleRate: 16_000, chunkFrameCount: 113)
        let pcm = try await PsychoFrameTools.extractPCM(request)
        #expect(pcm.frameCount == 16_000)
        #expect(pcm.timingProvenance.resamplerLatencySamples > 0)
        #expect(abs((pcm.samples.floats.last ?? 0) - 0.25) < 0.001)
        var samples: [Float] = []
        for try await chunk in PsychoFrameTools.streamPCM(request) { samples += chunk.samples.floats }
        #expect(samples == pcm.samples.floats)
        let slice = try await PsychoFrameTools.extractPCM(.init(source: .file(url), timeRangeSeconds: 0.001...0.011,
                                                               targetSampleRate: 44_100))
        #expect(slice.frameCount == 441)
        #expect(abs(slice.actualStartSeconds - 44.0 / 44_100) < 1e-12)
        #expect(!slice.timingProvenance.hasExactBoundaries)
    }

    @Test func matroskaClock() async throws {
        let url = try fixture(matroska(), ext: "mkv")
        defer { try? FileManager.default.removeItem(at: url) }
        let pcm = try await PsychoFrameTools.extractPCM(.init(source: .file(url), targetSampleRate: 44_100))
        let peaks = try await PsychoFrameTools.extractWaveformPeaks(from: .file(url), bucketCount: 2)
        #expect(pcm.actualStartTime == peaks.startTime)
        #expect(abs(pcm.actualStartSeconds - 0.001) < 1e-10)
        #expect(pcm.frameCount == 4410)
        #expect(abs(pcm.timingProvenance.uncertaintySeconds - 0.0005) < 1e-10)
    }

    @Test func packetPriming() throws {
        var storage = av_packet_alloc()
        defer { av_packet_free(&storage) }
        let packet = try #require(storage)
        #expect(PCMPriming.skip(UnsafePointer(packet), initialPadding: 1024) == 1024)
        let side = try #require(av_packet_new_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, 10))
        side.initialize(repeating: 0, count: 10)
        side[0] = 0x38
        side[1] = 0x01
        #expect(PCMPriming.skip(UnsafePointer(packet), initialPadding: 312) == 312)
        #expect(PCMPriming.skip(UnsafePointer(packet), initialPadding: 1024) == 312)
    }

    @Test func discontinuities() throws {
        var placement = PCMPlacement()
        var timing = PCMTimingProvenance(rate: 48_000)
        let first = try placement.place(start: -12, count: 20, timing: &timing)
        #expect(first.drop == 12)
        let gap = try placement.place(start: 14, count: 8, timing: &timing)
        #expect(gap.gap == 6)
        let overlap = try placement.place(start: 18, count: 10, timing: &timing)
        #expect(overlap.drop == 4)
        #expect(placement.end == 28)
        #expect(timing.negativePTSTrim == 12)
        #expect(timing.gapCount == 1)
        #expect(timing.overlapCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func cancellationOnDemand() async throws {
        let url = try fixture(wave([Int16](repeating: 0, count: 48_000), rate: 48_000, channels: 1), ext: "wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            var iterator = PsychoFrameTools.streamPCM(.init(source: .file(url), chunkFrameCount: 16)).makeAsyncIterator()
            let first = try await iterator.next()
            #expect(first?.frameCount == 16)
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let next = try await iterator.next()
                #expect(next == nil)
            } catch is CancellationError {}
        }
        try await task.value
    }

    private func fixture(_ bytes: Data, ext: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try bytes.write(to: url)
        return url
    }

    private func wave(_ samples: [Int16], rate: Int, channels: Int) -> Data {
        var data = Data("RIFF".utf8)
        func write<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        write(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        write(UInt32(16))
        write(UInt16(1))
        write(UInt16(channels))
        write(UInt32(rate))
        write(UInt32(rate * channels * 2))
        write(UInt16(channels * 2))
        write(UInt16(16))
        data.append(contentsOf: "data".utf8)
        write(UInt32(samples.count * 2))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    // Single PCM track with a millisecond timebase and nonzero first tick.
    private func matroska() -> Data {
        func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
            id + [0x40 | UInt8(body.count >> 8), UInt8(truncatingIfNeeded: body.count)] + body
        }
        let header = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Array("matroska".utf8)))
        let info = element([0x15, 0x49, 0xa9, 0x66], element([0x2a, 0xd7, 0xb1], [0x0f, 0x42, 0x40]))
        let rate = withUnsafeBytes(of: Double(44_100).bitPattern.bigEndian) { Array($0) }
        let audio = element([0xe1], element([0xb5], rate) + element([0x9f], [1]) + element([0x62, 0x64], [16]))
        let codec = element([0x86], Array("A_PCM/INT/LIT".utf8))
        let entry = element([0xae], element([0xd7], [1]) + element([0x83], [2]) + codec + audio)
        let tracks = element([0x16, 0x54, 0xae, 0x6b], entry)
        let block = element([0xa3], [0x81, 0, 1, 0x80] + [UInt8](repeating: 0, count: 8820))
        let cluster = element([0x1f, 0x43, 0xb6, 0x75], element([0xe7], [0]) + block)
        return Data(header + element([0x18, 0x53, 0x80, 0x67], info + tracks + cluster))
    }
}
