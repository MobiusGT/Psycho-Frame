import AVFoundation
import Foundation
@testable import PsychoFrame
@testable import ReelEngine
import Synchronization
import Testing

extension Fixtures {
    func timeline(_ name: String = "dual.mkv", videoOnly: Bool = false) async throws -> URL {
        var options = ["-f", "lavfi", "-i", "testsrc2=size=128x80:rate=25:duration=2"]
        if !videoOnly {
            options += ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2,volume=0:enable='gte(t,1)':eval=frame",
                        "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=2",
                        "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:a", "pcm_s16le",
                        "-metadata:s:a:0", "language=jpn", "-metadata:s:a:1", "language=eng"]
        }
        return try await make(name, options + ["-c:v", "ffv1", "-g", "5"])
    }
}

@MainActor
func waitForTimeline(_ predicate: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await predicate()) {
        try #require(ContinuousClock.now < deadline, "Timed out waiting for timeline state")
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Suite @MainActor struct TimelinePlaybackTests {
    @Test func preRollCompletionAndLoop() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let player = PsychoFrameController(configuration: .init(enabledCapabilities: [.boundedRangePlayback], audioOutputEnabled: false))
        try await player.open(.file(fixtures.timeline(videoOnly: true)))
        var calls = 0
        try await player.playRange(.init(startMs: 120, endMs: 240), preRoll: .milliseconds(500)) { calls += 1 }
        #expect(player.activeRange?.start == .zero)
        await player.setRate(1.5)
        try await waitForTimeline { calls == 1 }
        #expect(player.playbackState == .paused)
        #expect(abs(player.clock.currentTime.seconds - 0.24) < 0.002)
        try await player.playRange(.init(startMs: 300, endMs: 400), preRoll: .milliseconds(50), loop: true) { calls += 1 }
        let generation = await player.clock.generation
        try await waitForTimeline { await player.clock.generation >= generation + 2 }
        #expect(player.activeRange?.start.seconds == 0.25)
        await player.pause()
        #expect(player.activeRange == nil)
        #expect(calls == 1)
        await player.close()
    }

    @Test func supersededRangeDoesNotComplete() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let player = PsychoFrameController(configuration: .init(enabledCapabilities: [.boundedRangePlayback], audioOutputEnabled: false))
        let url = try await fixtures.timeline(videoOnly: true)
        try await player.open(.file(url))
        var stale = 0
        let range = PlaybackRange(startMs: 40, endMs: 140)
        for _ in 0..<3 { try await player.playRange(range) { stale += 1 } }
        try await player.seek(.zero)
        try await waitForTimeline { player.clock.currentTime.seconds > 0.2 }
        try await player.playRange(range) { stale += 1 }
        player.cancelActiveRange()
        try await player.playRange(range) { stale += 1 }
        await player.pause()
        try await player.playRange(range) { stale += 1 }
        try await player.open(.file(url))
        try await player.playRange(range) { stale += 1 }
        await player.close()
        try await Task.sleep(for: .milliseconds(150))
        #expect(stale == 0)
    }

    @Test func swapAndSynchronizeIndependentClocks() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let first = try await fixtures.timeline("one.mkv", videoOnly: true)
        let second = try await fixtures.timeline("two.mkv", videoOnly: true)
        let settings = PsychoFrameConfiguration(enabledCapabilities: [.sourceSwap, .packetIndex, .clockSync], audioOutputEnabled: false)
        let player = PsychoFrameController(configuration: settings)
        try await player.open(.file(first))
        player.viewportDisplayPolicy = .init(cropMode: .rawCoded)
        await player.setRate(1.5)
        try await player.seek(CMTime(value: 12, timescale: 25))
        let original = player.engine
        let probe = try await player.swapSource(to: .file(second))
        _ = try #require(await player.waitForPacketIndex())
        #expect(await original?.playbackState == .idle)
        #expect(probe.codecName == "ffv1")
        #expect(player.playbackState == .paused)
        #expect(player.currentFrameIndex == 12)
        #expect(abs(player.clock.currentTime.seconds - 0.48) < 0.002)
        #expect(player.rate == 1.5)
        #expect(player.viewportDisplayPolicy.cropMode == .rawCoded)
        await player.play()
        try await player.swapSource(to: .file(first))
        #expect(player.playbackState == .playing)
        await player.pause()
        weak var released: PsychoFrameController?
        do {
            let follower = PsychoFrameController(configuration: settings)
            released = follower
            try await follower.open(.file(second))
            player.attachFollower(follower)
            follower.attachFollower(player)
            try await player.seek(CMTime(value: 15, timescale: 25))
            try await waitForTimeline { abs(follower.clock.currentTime.seconds - 0.6) < 0.001 }
            await player.setRate(0.75)
            #expect(follower.rate == 0.75)
            await player.play()
            #expect(follower.playbackState == .playing)
            try await follower.seek(.zero)
            try await waitForTimeline { abs((follower.clock.currentTime - player.clock.currentTime).seconds) < 0.04 }
            await player.pause()
            #expect(follower.playbackState == .paused)
            #expect(abs((follower.clock.currentTime - player.clock.currentTime).seconds) < 0.002)
            player.detachFollower(follower)
            await player.setRate(1)
            #expect(follower.rate == 0.75)
            player.attachFollower(follower)
        }
        try await waitForTimeline { released == nil }
        await player.close()
    }

    @Test func unindexedSwapNormalizesDifferentStreamOrigins() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let original = try await fixtures.vfr()
        let next = try await fixtures.timeline(videoOnly: true)
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.sourceSwap, .backgroundKeyframeThumbnailStrip], audioOutputEnabled: false
        ))
        try await player.open(.file(original))
        try await player.seek(CMTime(value: 313, timescale: 1_000))
        #expect(abs(player.clock.rawTime.seconds - 1.563) < 0.001)
        try await player.swapSource(to: .file(next))
        #expect(abs(player.clock.currentTime.seconds - 0.313) < 0.001)
        try await player.swapSource(to: .file(original), preservingTime: false)
        #expect(abs(player.clock.currentTime.seconds) < 0.001)
        var strip = try player.generateThumbnailStrip(count: 1, maxDimension: 32).makeAsyncIterator()
        let image = try await strip.next()
        #expect(image?.time.rawPTS == 1_250)
        #expect(image?.time.normalizedPTS == 0)
        await player.close()
    }

    @Test func disabledCapabilitiesStayIdle() async throws {
        let player = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        #expect(player.audioPeaks == nil)
        #expect(player.syncTask == nil)
        #expect(player.peakTask == nil)
        #expect(player.burstPlayer == nil)
        await #expect(throws: TimelineError.disabled(.externalAudioSync)) { try await player.attachExternalAudio(nil) }
        await #expect(throws: TimelineError.disabled(.boundedRangePlayback)) {
            try await player.playRange(.init(startMs: 0, endMs: 100))
        }
    }

    @Test func multiJumpKeyframeAndCoalescedSeeking() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.timeline("seeking.mkv")
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.packetIndex, .gopRingBuffer, .liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: true
        ))
        try await player.load(.file(url))
        _ = try #require(await player.waitForPacketIndex())

        // Duration and relative jumps (25fps, keyframes every 5 frames = 0.2s).
        let duration = try #require(player.durationSeconds)
        #expect(duration >= 1.9 && duration <= 2.1)

        let script = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 128
        PlayResY: 80
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,20,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,1,0,2,4,4,4,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:00.80,Default,,0,0,0,,{\\an8\\pos(64,12)}EARLY
        Dialogue: 0,0:00:01.00,0:00:01.90,Default,,0,0,0,,{\\an2\\pos(64,74)}LATE
        """
        try await player.setLiveASSOverride(script, slot: .primary)
        #expect((player.renderedSubtitleRects.first?.normalizedRect.midY ?? 1) < 0.45)

        // Relative seek forward +0.6s and back -0.4s.
        try await player.seek(bySeconds: 0.6, exact: true)
        #expect(player.currentFrameIndex == 15)
        try await player.seek(bySeconds: -0.4, exact: true)
        #expect(player.currentFrameIndex == 5)

        // Keyframe stepping via VideoPacketIndex.
        try await player.seekToKeyframe(direction: .forward)
        #expect(player.currentFrameIndex == 10)
        try await player.seekToKeyframe(direction: .forward)
        #expect(player.currentFrameIndex == 15)
        try await player.seekToKeyframe(direction: .backward)
        #expect(player.currentFrameIndex == 10)
        try await player.seekToKeyframe(direction: .backward)
        #expect(player.currentFrameIndex == 5)

        // Rapid coalesced scrub drag while paused followed by exact commit lands cleanly with synced subtitles.
        for step in 1...8 {
            player.seekCoalesced(to: CMTime(seconds: Double(step) * 0.18, preferredTimescale: 1_000_000), exact: false)
        }
        player.seekCoalesced(to: CMTime(seconds: 1.2, preferredTimescale: 1_000_000), exact: true)
        try await waitForTimeline {
            player.coalescedSeekTask == nil && player.playbackState == .paused && player.currentFrameIndex == 30
        }
        #expect((player.renderedSubtitleRects.first?.normalizedRect.midY ?? 0) > 0.55)

        // Rapid coalesced scrub drag while playing resumes playback and audio cleanly at final target.
        let engine = try #require(player.engine)
        let observedGens = Mutex<Set<UInt64>>([])
        await engine.setAudioObserver { _, generation in
            observedGens.withLock { _ = $0.insert(generation) }
        }
        await player.play()
        #expect(player.playbackState == .playing)
        let preScrubGen = await player.clock.generation
        for target in [0.2, 1.5, 0.4, 1.3, 0.8] {
            player.seekCoalesced(to: CMTime(seconds: target, preferredTimescale: 1_000_000), exact: false)
            try await Task.sleep(for: .milliseconds(5))
        }
        player.seekCoalesced(to: CMTime(seconds: 1.2, preferredTimescale: 1_000_000), exact: true)
        try await waitForTimeline {
            player.coalescedSeekTask == nil
                && player.playbackState == .playing
                && player.clock.currentTime.seconds >= 1.15
                && observedGens.withLock { $0.contains { $0 > preScrubGen } }
        }
        #expect(player.playbackState == .playing)
        await player.close()
    }
}
