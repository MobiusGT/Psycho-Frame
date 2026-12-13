import CoreGraphics
import CoreMedia
import Foundation
@testable import PsychoFrame
import ReelEngine
import Synchronization
import Testing

@Suite struct OffClockToolsTests {
    @Test @MainActor func captureIsIndependentAndHonorsDisplayPolicy() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.tracks()
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture, .frameTap], audioOutputEnabled: false
        ))
        try await player.open(.file(url))
        let before = try #require(await player.stepFrame(by: 1))
        let stats = player.gopRingBufferStats
        let clock = player.clock.currentTime
        let generation = await player.clock.generation
        let image = try await player.captureFrame(atMs: 500)
        #expect(await player.clock.generation == generation)
        #expect(image.width == 192 && image.height == 90)
        player.colorOverride = .init(matrix: .bt601, range: .full)
        await player.displayOverrideSyncTask?.value
        let correctedGeneration = await player.clock.generation
        let corrected = try await player.captureFrame(atMs: 500, includeSubtitles: true)
        #expect(await player.clock.generation == correctedGeneration)
        let originalData = try #require(image.dataProvider?.data)
        let correctedData = try #require(corrected.dataProvider?.data)
        #expect(!CFEqual(originalData, correctedData))
        player.viewportDisplayPolicy = .init(cropMode: .rawCoded, aspectMode: .storagePAR)
        await player.displayOverrideSyncTask?.value
        let rawGeneration = await player.clock.generation
        let raw = try await player.captureFrame(at: .init(milliseconds: 500))
        #expect(raw.width == 160 && raw.height == 96)
        #expect(await player.clock.generation == rawGeneration)
        #expect(player.clock.currentTime == clock)
        #expect(player.gopRingBufferStats == stats)
        #expect(await player.currentFrameSnapshot()?.lumaChecksum() == before.lumaChecksum())
        await player.close()
    }

    @Test(arguments: [48_000, 44_100]) func exactOriginAndToneSplit(_ rate: Int) async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("offset.mkv", [
            "-f", "lavfi", "-i", "aevalsrc=if(lt(t\\,0.5)\\,0.5*sin(2*PI*440*t)\\,0):s=\(rate):d=1",
            "-output_ts_offset", "1.375", "-c:a", "pcm_s16le"
        ])
        let result = try await PsychoFrameTools.extractWaveformPeaks(from: .file(url), bucketCount: 10)
        #expect(result.startTime == RationalTime(rawPTS: 1_375, timebase: Rational(1, 1_000)))
        #expect(result.duration == RationalTime(rawPTS: Int64(rate), timebase: Rational(1, Int32(rate))))
        #expect(result.buckets.prefix(5).allSatisfy { abs($0.rms - 0.35355) < 0.0001 })
        #expect(result.buckets.suffix(5).allSatisfy { $0.min == 0 && $0.max == 0 && $0.rms == 0 })
        await #expect(throws: TimelineError.invalidTrack) {
            try await PsychoFrameTools.extractWaveformPeaks(from: .file(url), trackIndex: 5, bucketCount: 1)
        }
    }

    @Test func thumbnailCountKeyframesAndCancellation() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.timeline(videoOnly: true)
        let index = try await PsychoFrameTools.indexVideoPackets(.file(url))
        let keys = Set(index.keyframeIndices.map { index.entries[$0].pts })
        var times: [Int64] = []
        for try await item in PsychoFrameTools.generateThumbnailStrip(from: .file(url), count: 7, maxDimension: 48) {
            #expect(item.index == times.count)
            #expect(item.image.width == 48 && item.image.height == 30)
            #expect(keys.contains(item.time.rawPTS))
            times.append(item.time.rawPTS)
        }
        #expect(times.count == 7)
        #expect(times == times.sorted())
        #expect(Set(times).count >= 5)
        let task = Task {
            var total = 0
            do {
                for try await _ in PsychoFrameTools.generateThumbnailStrip(from: .file(url), count: 1_000, maxDimension: 64) {
                    total += 1
                    if total == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            } catch is CancellationError {}
            return total
        }
        #expect(try await task.value == 2)
    }

    @Test func matroskaPacketCopyAndCancellation() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.timeline()
        let output = fixtures.directory.appending(path: "copy.mkv")
        let range = PlaybackRange(startMs: 400, endMs: 1_400)
        let values = Mutex<[Double]>([])
        try await PsychoFrameTools.exportLosslessClip(from: .file(url), range: range, to: output) { value in
            values.withLock { $0.append(value) }
        }
        let progress = values.withLock { $0 }
        #expect(progress.first == 0 && progress.last == 1 && progress == progress.sorted())
        let info = try await MediaProber.probe(.file(output))
        #expect(info.audioTracks.map(\.languageCode) == ["jpn", "eng"])
        #expect(info.codecName == "ffv1")
        #expect(abs((info.duration?.milliseconds ?? 0) - 1_000) < 25)
        let originals = try videoPayloads(url)
        try #require(originals.count >= 35)
        #expect(try videoPayloads(output) == Array(originals[10..<35]))
        let image = try await PsychoFrameTools.captureFrame(from: .file(output), at: .init(milliseconds: 200))
        #expect(image.width == 128)
        await #expect(throws: ClipExportError.destinationExists(output.path)) {
            try await PsychoFrameTools.exportLosslessClip(from: .file(url), range: range, to: output)
        }
        let cancelled = fixtures.directory.appending(path: "cancelled.mkv")
        let task = Task {
            try await PsychoFrameTools.exportLosslessClip(from: .file(url), range: range, to: cancelled) { progress in
                if progress > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let names = try FileManager.default.contentsOfDirectory(atPath: fixtures.directory.path)
        #expect(!names.contains("cancelled.mkv") && !names.contains { $0.hasPrefix(".clip-") })
    }

    @Test func reorderedFramesKeepTheirFutureReferenceAtTheCut() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("reordered.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=128x80:rate=25:duration=2",
            "-c:v", "libx264", "-g", "25", "-bf", "3", "-x264-params", "b-adapt=0:scenecut=0"
        ])
        let output = fixtures.directory.appending(path: "reordered-copy.mkv")
        try await PsychoFrameTools.exportLosslessClip(from: .file(url), range: .init(startMs: 0, endMs: 440), to: output)
        let last = RationalTime(milliseconds: 400)
        let original = try await PsychoFrameTools.captureFrame(from: .file(url), at: last)
        let copied = try await PsychoFrameTools.captureFrame(from: .file(output), at: last)
        let expected = try #require(original.dataProvider?.data)
        let actual = try #require(copied.dataProvider?.data)
        #expect(CFEqual(expected, actual))
    }

    @Test func applePassthrough() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("original.mp4", [
            "-f", "lavfi", "-i", "testsrc2=size=128x80:rate=25:duration=2",
            "-c:v", "libx264", "-g", "5", "-bf", "0"
        ])
        let output = fixtures.directory.appending(path: "output.mp4")
        try await PsychoFrameTools.exportLosslessClip(from: .file(url), range: .init(startMs: 400, endMs: 1_400), to: output)
        let info = try await MediaProber.probe(.file(output))
        #expect(info.codecName == "h264")
        #expect(abs((info.duration?.milliseconds ?? 0) - 1_000) < 42)
        let originals = try videoPayloads(url)
        try #require(originals.count >= 35)
        #expect(try videoPayloads(output) == Array(originals[10..<35]))
    }

    private func videoPayloads(_ url: URL) throws -> [Data] {
        let reader = try ReelEngine.MediaSource(url: url, trackLog: false)
        var result: [Data] = []
        while let packet = try reader.readPacket() {
            if packet.streamIndex == reader.videoStreamIndex { result.append(packet.data) }
        }
        try #require(result.count >= 25)
        return result
    }
}
