import AVFoundation
import Foundation
@testable import PsychoFrame
@testable import ReelEngine
import Synchronization
import Testing

@Suite @MainActor struct TimelineAudioTests {
    @Test func pitchPolicies() {
        #expect(PsychoFrameConfiguration.default.engineSettings.timePitchAlgorithm == .timeDomain)
        #expect(PsychoFrameConfiguration(audioTimePitchPolicy: .spectral).engineSettings.timePitchAlgorithm == .spectral)
        #expect(PsychoFrameConfiguration(audioTimePitchPolicy: .varispeed).engineSettings.timePitchAlgorithm == .varispeed)
        #expect(SlowMotionAudioPolicy.muteBelow(0.6).mutes(at: 0.5))
        #expect(!SlowMotionAudioPolicy.pitchCorrected.mutes(at: 0.5))
    }

    @Test func stepPCMAndDisabledPath() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.timeline()
        for enabled in [true, false] {
            let player = PsychoFrameController(configuration: .init(
                enabledCapabilities: enabled ? [.frameStepAudioBurst, .packetIndex, .frameTap] : [.packetIndex],
                audioOutputEnabled: false
            ))
            try await player.open(.file(url))
            var bursts: [FrameStepAudioBurst] = []
            player.setFrameStepAudioBurstHandler { bursts.append($0) }
            let frame = try await player.stepFrame(by: 3)
            #expect(bursts.count == (enabled ? 1 : 0))
            if enabled {
                let burst = try #require(bursts.first)
                #expect(burst.pts == frame?.pts)
                #expect(burst.pts.milliseconds == 120)
                #expect(burst.duration == .milliseconds(60))
                #expect(burst.frameCount == 2_880)
                #expect(burst.samples.first == 0 && burst.samples.last == 0)
                #expect(burst.samples.contains { abs($0) > 0.1 })
                #expect(burst.buffer?.interleavedSamples() == burst.samples)
            }
            #expect(player.burstPlayer == nil)
            await player.close()
        }
    }

    @Test func switchTracksAndRefreshPeaks() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.audioPeakTap], audioOutputEnabled: false, audioPeakBucketCount: 4
        ))
        try await player.open(.file(fixtures.timeline()))
        try await waitForTimeline { player.audioPeaks?.trackIndex == 1 }
        let peaks = try #require(player.audioPeaks)
        #expect(peaks.buckets.count == 4)
        #expect(peaks.sampleRate == 48_000)
        #expect(peaks.buckets[0].min < -0.12 && peaks.buckets[0].max > 0.12)
        #expect(abs(peaks.buckets[0].rms - 0.0884) < 0.001)
        #expect(peaks.buckets[3].rms == 0)
        await player.play()
        let generation = await player.clock.generation
        try await player.selectAudioTrack(2)
        #expect(player.tracks?.selectedAudio == 2)
        #expect(player.playbackState == .playing)
        #expect(await player.clock.generation == generation)
        try await waitForTimeline { player.audioPeaks?.trackIndex == 2 }
        #expect(player.audioPeaks?.buckets.allSatisfy { $0.rms == 0 } == true)
        try await player.selectAudioTrack(1)
        try await player.selectAudioTrack(nil)
        #expect(player.tracks?.selectedAudio == nil)
        #expect(player.audioPeaks == nil)
        await player.close()
    }

    @Test func customBurstOnUnbufferedStepRespectsMute() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameStepAudioBurst], audioOutputEnabled: false,
            slowMotionAudioPolicy: .muteBelow(0.6), frameStepAudioBurstDuration: .milliseconds(40)
        ))
        try await player.open(.file(fixtures.timeline()))
        var bursts: [FrameStepAudioBurst] = []
        player.setFrameStepAudioBurstHandler { bursts.append($0) }
        await player.setRate(0.5)
        _ = try await player.stepFrame(by: 1)
        #expect(bursts.isEmpty)
        await player.setRate(1)
        _ = try await player.stepFrame(by: 1)
        #expect(bursts.count == 1)
        #expect(bursts.first?.frameCount == 1_920)
        #expect(bursts.first?.pts.rawPTS == player.activeFrameRawPTS)
        await player.close()
    }

    @Test func externalTrackRestoresEmbeddedSelection() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let original = try await fixtures.timeline()
        let external = try await fixtures.timeline("other.mkv")
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.externalAudioSync, .audioPeakTap], audioOutputEnabled: false
        ))
        try await player.open(.file(original))
        try await player.selectAudioTrack(2)
        try await player.attachExternalAudio(.init(url: external, trackIndex: 1, offsetPTS: .init(milliseconds: -125)))
        try await waitForTimeline { player.audioPeaks?.trackIndex == 1 }
        #expect(player.tracks?.selectedAudio == nil)
        #expect(await player.engine?.audioDelay.microseconds == -125_000)
        try await player.attachExternalAudio(nil)
        try await waitForTimeline { player.audioPeaks?.trackIndex == 2 }
        #expect(player.tracks?.selectedAudio == 2)
        #expect(await player.engine?.audioDelay.microseconds == 0)
        await player.close()
    }

    @Test func externalAudioUsesVideoClock() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let video = try await fixtures.timeline("preview.mkv", videoOnly: true)
        let audio = try await fixtures.make("source.wav", ["-f", "lavfi", "-i", "sine=f=220:r=48000:d=3", "-c:a", "pcm_s16le"])
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.externalAudioSync, .audioPeakTap, .boundedRangePlayback], audioOutputEnabled: false
        ))
        try await player.open(.file(video))
        let engine = try #require(player.engine)
        let observed = Mutex<[UInt64: Int64]>([:])
        await engine.setAudioObserver { block, generation in
            observed.withLock { if $0[generation] == nil { $0[generation] = block.startSample } }
        }
        let attachment = ExternalAudioSource(url: audio, offsetPTS: .init(rawPTS: 1, timebase: Rational(1, 8)))
        try await player.attachExternalAudio(attachment)
        let initial = await player.clock.generation
        try await waitForTimeline { observed.withLock { $0[initial] != nil } }
        #expect(observed.withLock { $0[initial] } == 6_000)
        try await waitForTimeline { player.audioPeaks?.trackIndex == 0 }
        await player.play()
        await player.setRate(0.5)
        try await player.seek(CMTime(value: 1, timescale: 2))
        let sought = await player.clock.generation
        try await waitForTimeline { observed.withLock { $0[sought] != nil } }
        #expect(observed.withLock { $0[sought] } == 24_000)
        await player.pause()
        try await player.playRange(.init(startMs: 250, endMs: 360), loop: true)
        try await waitForTimeline { observed.withLock { $0[sought + 2] != nil } }
        #expect(observed.withLock { $0[sought + 2] } == 12_000)
        await player.pause()
        try await player.attachExternalAudio(nil)
        #expect(player.externalAudioSource == nil)
        #expect(await engine.audioCodecName == nil)
        #expect(await engine.hasAudioOutput == false)
        try await player.attachExternalAudio(attachment)
        try await player.open(.file(video))
        #expect(player.externalAudioSource == nil)
        await player.close()
    }
}
