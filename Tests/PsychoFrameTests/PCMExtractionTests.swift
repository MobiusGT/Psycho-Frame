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

    struct CompressedPrimingCase: Sendable, CustomTestStringConvertible {
        let name: String
        let ext: String
        let expectedPriming: Int
        let base64: String
        var testDescription: String { name }
    }

    @Test(arguments: [
        CompressedPrimingCase(
            name: "aac_mp4_1024", ext: "mp4", expectedPriming: 1024,
            base64: """
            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\
            YQAAAAEAAAAATGF2ZjYzLjEuMTAx
            """
        ),
        CompressedPrimingCase(
            name: "aac_at_mp4_2112", ext: "mp4", expectedPriming: 2112,
            base64: """
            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
            """
        ),
        CompressedPrimingCase(
            name: "opus_ogg_312", ext: "ogg", expectedPriming: 312,
            base64: """
            T2dnUwACAAAAAAAAAABGHtmnAAAAAC1GvCkBE09wdXNIZWFkAQE4AYC7AAAAAABPZ2dTAAAAAAAAAAAAAEYe2acBAAAAizbnDwE8\
            T3B1c1RhZ3MMAAAATGF2ZjYzLjEuMTAxAQAAABwAAABlbmNvZGVyPUxhdmM2My4xLjEwMSBsaWJvcHVzT2dnUwAEOB8AAAAAAABG\
            HtmnAgAAAEfUIJEJAwMDA3c9PTEq+P/++P/++P/++P/+eIR6B08STr+KtooQsNVDNPhHXLjRoJT6Ny+BXiYeYDGKaLW8RYq+uIw6\
            vq3o9LVGTr38NSqx00aZcoNVRtWGQl1uu/TSNeC/8sY9c21UYnFl5/L0gNj1jKN+7rw7UrjaWju1AiD6KGauOo4bSRKWdELc+jTt\
            1pl4reWCEKwGL7Hg1fJ5WJB1TI4xHzOAshbf2O8Osxy5+qOT1XXbPvOUM2txeIA8F0gb6m0tVeQEfSb9b1qNeKUcCMyvG+7GfhV9\
            KSOxl/YM7BllCP46klSLy+1IMUgUZijWVBavwu/7cHGmR63xGDxozNkCLNZPWtjQkHgGbsdggOMaZt4srZ2EGhq3fYPj854/G29B\
            fJtjcOlFNWdEzHGpDBL/M37Cp3jApqN4PKGAMljlBfoNnzAvSYqblhCsOZWqdB7FXHE+F0TYXJ4QuTw/0Ff6CgA=
            """
        ),
        CompressedPrimingCase(
            name: "opus_mkv_312", ext: "mkv", expectedPriming: 312,
            base64: """
            GkXfo6NChoEBQveBAULygQRC84EIQoKIbWF0cm9za2FCh4EEQoWBAhhTgGcBAAAAAAADtxFNm3TAv4QhKpRfTbuLU6uEFUmpZlOs\
            gaFNu4tTq4QWVK5rU6yB7027jFOrhBJUw2dTrIIBa027jFOrhBxTu2tTrIIDm+wBAAAAAAAAUwAAAAAAAAAAAAAAAAAAAAAAAAAA\
            AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFUmpZsm/hNYWPtQq\
            17GDD0JATYCMTGF2ZjYzLjEuMTAxV0GMTGF2ZjYzLjEuMTAxc6SQrqY0eg+vRqZJYj9+BGc92USJiEBlAAAAAAAAFlSua/e/hC4H\
            tdiuAQAAAAAAAGjXgQFzxYiSOgleWuph9JyBACK1nIN1bmSIgQCGhkFfT1BVU1aqg2MuoFa7hATEtACDgQIj44OEATEtAOGRn4EB\
            tYhA53AAAAAAAGJkgRBV7oEAY6KTT3B1c0hlYWQBATgBgLsAAAAAABJUw2dAgb+Eem4iXnNzn2PAgGfImUWjh0VOQ09ERVJEh4xM\
            YXZmNjMuMS4xMDFzc9ZjwItjxYiSOgleWuph9GfIoUWjh0VOQ09ERVJEh5RMYXZjNjMuMS4xMDEgbGlib3B1c2fIoUWjiERVUkFU\
            SU9ORIeTMDA6MDA6MDAuMTY4MDAwMDAwAB9DtnVBo7+EQhrym+eBAKOHgQAAgPj//qOHgQAVgPj//qOHgQApgPj//qOHgQA9gPj/\
            /qP7gQBRgHiEegdPEk6/iraKELDVQzT4R1y40aCU+jcvgV4mHmAximi1vEWKvriMOr6t6PS1Rk69/DUqsdNGmXKDVUbVhkJdbrv0\
            0jXgv/LGPXNtVGJxZefy9IDY9Yyjfu68O1K42lo7tQIg+ihmrjqOG0kSlnRC3Po07daZo8GBAGWAeK3lghCsBi+x4NXyeViQdUyO\
            MR8zgLIW39jvDrMcufqjk9V12z7zlDNrcXiAPBdIG+ptLVXkBH0m/W9ajaPBgQB5gHilHAjMrxvuxn4VfSkjsZf2DOwZZQj+OpJU\
            i8vtSDFIFGYo1lQWr8Lv+3Bxpket8Rg8aMzZAizWT1rY0JCjtYEAjYB4Bm7HYIDjGmbeLK2dhBoat32D4/OePxtvQXybY3DpRTVn\
            RMxxqQwS/zN+wqd4wKajoLqhroEAoQB4PKGAMljlBfoNnzAvSYqblhCsOZWqdB7FXHE+F0TYXJ4QuTw/0Ff6CgCbgQd1ooQAzf5g\
            HFO7a5e/hN91/xS7j7OBALeK94EB8YIB8vCBCQ==
            """
        )
    ])
    func compressedPrimingSingleTrim(fixtureCase: CompressedPrimingCase) async throws {
        // Each embedded 48 kHz mono stream encodes 80 ms silence (3840 samples), 60 ms 1 kHz sine, 20 ms silence.
        // Trimming priming exactly once puts tone onset at sample 3840; missing or double-trimming shifts it by >= 312 samples.
        let bytes = try #require(Data(base64Encoded: fixtureCase.base64, options: .ignoreUnknownCharacters))
        let url = try fixture(bytes, ext: fixtureCase.ext)
        defer { try? FileManager.default.removeItem(at: url) }

        let request = PCMExtractionRequest(source: .file(url), targetSampleRate: 48_000, channelLayout: .mono, chunkFrameCount: 256)
        let pcm = try await PsychoFrameTools.extractPCM(request)
        let peaks = try await PsychoFrameTools.extractWaveformPeaks(from: .file(url), bucketCount: 8)

        #expect(pcm.actualStartTime == peaks.startTime)
        #expect(abs(pcm.actualStartSeconds) < 1e-6, "Expected zero start for \(fixtureCase.name), got \(pcm.actualStartSeconds)")
        #expect(pcm.timingProvenance.encoderDelayTrim == fixtureCase.expectedPriming)
        #expect(pcm.timingProvenance.negativePTSTrim == 0)

        let floats = pcm.samples.floats
        let onset = try #require(floats.firstIndex { abs($0) > 0.15 }, "Missing tone onset in \(fixtureCase.name)")
        #expect(abs(onset - 3840) <= 48,
                "Expected single-trimmed onset near 3840 for \(fixtureCase.name), got \(onset) (priming=\(fixtureCase.expectedPriming))")

        var streamed: [Float] = []
        for try await chunk in PsychoFrameTools.streamPCM(request) {
            streamed += chunk.samples.floats
        }
        #expect(streamed == floats)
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
