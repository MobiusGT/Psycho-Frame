import CoreMedia
import Foundation
@testable import PsychoFrame
import ReelCore
import Testing

@Suite struct PacketIndexTests {
    @Test func cfrBFrameIndexIsPresentationOrderedWithExactKeyframes() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("cfr_bframes.mp4", [
            "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=30:duration=2",
            "-c:v", "libx264", "-bf", "3", "-g", "15", "-keyint_min", "15", "-sc_threshold", "0",
            "-video_track_timescale", "90000"
        ])

        let index = try await PsychoFrameTools.indexVideoPackets(.file(url))
        #expect(index.count == 60)
        #expect(index.timebase == Rational(1, 90_000))
        #expect(!index.isVariableFrameRate)
        #expect(index.keyframeIndices == [0, 15, 30, 45])

        // Presentation order must be strictly ascending with matching frame indices.
        for i in 0..<index.count {
            let entry = try #require(index.entry(atFrameIndex: i))
            #expect(entry.frameIndex == i)
            #expect(entry.duration == 3_000)
            if i > 0 {
                let prev = try #require(index.entry(atFrameIndex: i - 1))
                #expect(entry.pts > prev.pts)
            }
        }
        #expect(index.entry(atFrameIndex: -1) == nil)
        #expect(index.entry(atFrameIndex: 60) == nil)

        // Exact O(log n) lookups.
        let frame10 = try #require(index.entry(atFrameIndex: 10))
        #expect(index.nearestFrame(toPTS: frame10.pts)?.frameIndex == 10)
        #expect(index.nearestFrame(toPTS: frame10.pts + 1_000)?.frameIndex == 10)
        #expect(index.nearestFrame(toPTS: frame10.pts + 2_000)?.frameIndex == 11)

        // Normalized ms snapping (frame 15 is at 500 ms for 30 fps).
        let snapped500 = try #require(index.snapToNearestFrame(ms: 500.0))
        #expect(snapped500.frameIndex == 15)
        #expect(snapped500.isKeyframe)

        // Keyframe directional lookups around frame 20 (between keyframe 15 and keyframe 30).
        let frame20 = try #require(index.entry(atFrameIndex: 20))
        let frame25 = try #require(index.entry(atFrameIndex: 25))
        #expect(index.nearestKeyframe(toPTS: frame20.pts, direction: .backward)?.frameIndex == 15)
        #expect(index.nearestKeyframe(toPTS: frame20.pts, direction: .forward)?.frameIndex == 30)
        #expect(index.nearestKeyframe(toPTS: frame20.pts, direction: .nearest)?.frameIndex == 15)
        #expect(index.nearestKeyframe(toPTS: frame25.pts, direction: .nearest)?.frameIndex == 30)

        let key15 = try #require(index.entry(atFrameIndex: 15))
        #expect(index.nearestKeyframe(toPTS: key15.pts, direction: .backward)?.frameIndex == 15)
        #expect(index.nearestKeyframe(toPTS: key15.pts, direction: .forward)?.frameIndex == 15)
        #expect(index.nearestKeyframe(toPTS: key15.pts, direction: .nearest)?.frameIndex == 15)

        let first = try #require(index.entry(atFrameIndex: 0))
        let last = try #require(index.entry(atFrameIndex: 59))
        #expect(index.nearestKeyframe(toPTS: first.pts - 1, direction: .backward) == nil)
        #expect(index.nearestKeyframe(toPTS: last.pts + 1, direction: .forward) == nil)
    }

    @Test func vfrDetectionAndSnappingOnVariableFrameIntervals() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.vfr()

        let index = try await PsychoFrameTools.indexVideoPackets(.file(url))
        #expect(index.isVariableFrameRate)
        #expect(index.timebase == Rational(1, 1_000))
        #expect(index.startTimePTS == 1_250)
        #expect(index.entries.prefix(7).map(\.pts) == [1_250, 1_290, 1_410, 1_450, 1_490, 1_650, 1_690])

        // 160 ms normalized corresponds to raw PTS 1410 (frameIndex 2).
        #expect(index.snapToNearestFrame(ms: 160.0)?.frameIndex == 2)
        #expect(index.snapToNearestFrame(ms: 155.0)?.frameIndex == 2)
        #expect(index.snapToNearestFrame(ms: 400.0)?.frameIndex == 5)
    }

    @Test func cancellationAndControllerOptInBoundary() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.vfr()

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PsychoFrameTools.indexVideoPackets(.file(url))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        // Controller with .packetIndex disabled incurs zero packet indexing.
        let disabled = await MainActor.run {
            PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        }
        try await disabled.open(.file(url))
        await MainActor.run {
            #expect(disabled.packetIndex == nil)
            #expect(disabled.currentFrameIndex == nil)
            #expect(disabled.snapToNearestFrame(ms: 160) == nil)
        }
        await disabled.close()

        // Controller with .packetIndex enabled populates index, currentFrameIndex, and snapToNearestFrame.
        let enabled = await MainActor.run {
            PsychoFrameController(configuration: .init(
                enabledCapabilities: [.packetIndex],
                decoderPolicy: .forceSoftwareRaw,
                audioOutputEnabled: false
            ))
        }
        try await enabled.open(.file(url))
        let enabledIndex = try #require(await enabled.waitForPacketIndex())
        await MainActor.run {
            #expect(enabledIndex.isVariableFrameRate == true)
            #expect(enabled.currentFrameIndex == 0)
            #expect(enabled.snapToNearestFrame(ms: 160)?.frameIndex == 2)
        }
        try await enabled.seek(CMTime(value: 160, timescale: 1_000))
        await MainActor.run {
            #expect(enabled.currentFrameIndex == 2)
        }
        await enabled.close()
        await MainActor.run {
            #expect(enabled.packetIndex == nil)
            #expect(enabled.currentFrameIndex == nil)
        }
    }
}
