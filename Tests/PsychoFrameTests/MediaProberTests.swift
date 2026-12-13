import CoreMedia
import Foundation
@testable import PsychoFrame
import Testing

@Suite struct MediaProberTests {
    @Test func exactTimesDoNotRoundThroughSeconds() {
        let base = Rational(1_001, 30_000)
        let pts: Int64 = 9_007_199_254_741_005
        let stamp = RationalTime(rawPTS: pts, startPTS: pts - 7, timebase: base)
        #expect(stamp.rawPTS == pts)
        #expect(stamp.normalizedPTS == 7)
        #expect(stamp.rawCMTime.value == pts * 1_001)
        #expect(stamp.cmTime == CMTime(value: 7_007, timescale: 30_000))
        #expect(RationalTime.ticks(stamp.rawCMTime, in: base) == pts)
        #expect(RationalTime(rawPTS: -1, startPTS: -2, timebase: Rational(1, 1_000)).milliseconds == 1)
        #expect(RationalTime(rawPTS: .max, timebase: Rational(2, 2)).cmTime.value == .max)
        #expect(!RationalTime(rawPTS: .max, timebase: Rational(2, 1)).cmTime.isValid)
        #expect(!RationalTime(rawPTS: 3, timebase: Rational(1, 0)).cmTime.isValid)
    }

    @Test func cropAspectChaptersAndTracks() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let info = try await PsychoFrameTools.probe(.file(await fixtures.tracks()))
        #expect(info.codedSize == VideoSize(width: 160, height: 96))
        #expect(info.pixelCrop == PixelCrop(top: 2, bottom: 4, left: 6, right: 10))
        #expect(info.sampleAspectRatio == Rational(4, 3))
        #expect(info.displaySize == VideoSize(width: 192, height: 90))
        #expect(info.displayAspectRatio == Rational(32, 15))
        #expect(info.nominalFrameRate == Rational(24, 1))
        #expect(info.averageFrameRate == Rational(24, 1))
        #expect(info.estimatedFrameCount == 24)
        #expect(info.pixelFormat == "yuv422p10le")
        #expect(info.bitDepth == 10)
        #expect(info.color?.range == .limited)
        #expect(info.color?.primaries == "bt709")
        #expect(info.chapters.map(\.title) == ["Opening", "End"])
        #expect(info.chapters.last?.start.milliseconds == 500)
        #expect(info.chapters.last?.end?.milliseconds == 1_000)
        #expect(info.audioTracks.map(\.streamIndex) == [1, 2])
        #expect(info.audioTracks.map(\.languageCode) == ["eng", "jpn"])
        #expect(info.audioTracks.map(\.title) == ["Main", "Commentary"])
        #expect(info.audioTracks.map(\.channelLayout) == ["stereo", "mono"])
        #expect(info.audioTracks.map(\.sampleRate) == [48_000, 44_100])
        #expect(info.audioTracks.map(\.isDefault) == [true, false])
        #expect(info.audioTracks.allSatisfy { $0.codec == "flac" && !$0.isForced })
        let subtitle = try #require(info.subtitleTracks.first)
        #expect(info.subtitleTracks.count == 1)
        #expect(subtitle.streamIndex == 3)
        #expect(subtitle.title == "Signs")
        #expect(subtitle.codec == "subrip")
        #expect(subtitle.isForced && subtitle.isDefault)
        #expect(subtitle.languageCode == "eng")
    }

    @Test func nonZeroStreamStartAndVFRDuration() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let info = try await MediaProber.probe(.file(await fixtures.vfr()))
        #expect(info.codecName == "ffv1")
        #expect(info.timebase == Rational(1, 1_000))
        #expect(info.startTime?.rawPTS == 1_250)
        #expect(info.startTime?.normalizedPTS == 0)
        #expect(info.duration?.milliseconds == 920)
        let ts = try await MediaProber.probe(.file(await fixtures.interlaced()))
        #expect(ts.startTime?.rawPTS == 129_600)
        #expect(ts.timebase == Rational(1, 90_000))
        #expect(ts.duration?.milliseconds == 1_000)
        #expect(ts.color?.chromaLocation == "left")
    }

    @Test func cancellationAndFailedOpenAreIsolated() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.vfr()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PsychoFrameTools.probe(.file(url))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await #expect(throws: (any Error).self) {
            try await PsychoFrameTools.probe(.file(url.appendingPathExtension("absent")))
        }
        let result = try await PsychoFrameTools.probe(.file(url))
        #expect(result.streamIndex == 0)
    }
}
