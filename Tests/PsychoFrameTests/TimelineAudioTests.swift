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

    @Test func audiblePlaybackDefaultsTrackAutoSelectionAndNonZeroPCM() async throws {
        // Default interactive configuration enables audio output, and AudioOutput attaches audibly
        // in non-test processes while remaining silent inside swift test.
        #expect(PsychoFrameConfiguration.default.audioOutputEnabled)
        #expect(AudioOutput.attachDecision(mode: .playback, allowsAudio: false, isTestProcess: false) == .audible)
        #expect(AudioOutput.attachDecision(mode: .playback, allowsAudio: false, isTestProcess: true) == .none)
        let fullGain = AudioOutput.rendererSettings(volume: 100.0, muted: false, decision: .audible)
        #expect(fullGain.gain == 1.0 && !fullGain.muted)

        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        // The feeder can prime the first second before the observer is attached.
        // Keep the test tone present in the subsequent playback buffers too.
        let url = try await fixtures.make("audible_default.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=128x80:rate=25:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
            "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=3",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "ffv1", "-c:a", "pcm_s16le"
        ])
        let player = PsychoFrameController(configuration: .init(audioOutputEnabled: true))
        try await player.load(.file(url))

        // Default/first embedded audio track is auto-selected, active audio session exists,
        // volume defaults to 1.0 (100.0 on engine), and unmuted.
        #expect(player.tracks?.selectedAudio == 1)
        #expect(player.volume == 1.0)
        #expect(!player.isMuted)
        let engine = try #require(player.engine)
        #expect(await engine.hasActiveAudioSession)
        #expect(await engine.audioCodecName == "pcm_s16le")
        #expect(await engine.audioVolume == 100.0)
        #expect(await engine.isAudioMuted == false)

        // Observe decoded PCM buffers delivered during playback (test process stays silent).
        let peakSample = Mutex<Float>(0)
        let bufferCount = Mutex<Int>(0)
        await engine.setAudioObserver { buffer, _ in
            let maxAbs = buffer.interleavedSamples().reduce(Float(0)) { max($0, abs($1)) }
            peakSample.withLock { $0 = max($0, maxAbs) }
            bufferCount.withLock { $0 += 1 }
        }

        await player.play()
        try await waitForTimeline { bufferCount.withLock { $0 >= 3 } && peakSample.withLock { $0 > 0.1 } }
        #expect(peakSample.withLock { $0 > 0.1 })
        await player.pause()
        await player.close()
    }

    @Test func volumeMuteRateAndPostSeekAudioResumption() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        // Keep enough media past the 1 s audio read-ahead so 1.5x playback
        // and pause/resume never hit EOF under parallel test load.
        let url = try await fixtures.make("audio_resume.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=128x80:rate=25:duration=5",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=5",
            "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=5",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "ffv1", "-c:a", "pcm_s16le"
        ])
        let player = PsychoFrameController(configuration: .init(
            audioOutputEnabled: true,
            slowMotionAudioPolicy: .muteBelow(0.6)
        ))
        try await player.load(.file(url))
        let engine = try #require(player.engine)

        // Volume clamping and engine synchronization.
        player.volume = -0.5
        #expect(player.volume == 0.0)
        player.volume = 1.8
        #expect(player.volume == 1.0)
        player.volume = .nan
        #expect(player.volume == 1.0)
        await player.setVolume(0.5)
        #expect(abs(player.volume - 0.5) < 0.001)
        #expect(abs(await engine.audioVolume - 50.0) < 0.01)

        // Mute state persists across rate changes and preserves the active AudioSession.
        await player.setMuted(true)
        #expect(await engine.isAudioMuted == true)
        #expect(await engine.hasActiveAudioSession == true)
        await player.setRate(0.5)
        #expect(await engine.isAudioMuted == true)
        await player.setRate(1.0)
        #expect(await engine.isAudioMuted == true)
        await player.setMuted(false)
        #expect(await engine.isAudioMuted == false)
        await player.setVolume(1.0)

        let observedStarts = Mutex<[UInt64: Int64]>([:])
        let observedCounts = Mutex<[UInt64: Int]>([:])
        await engine.setAudioObserver { buffer, generation in
            observedStarts.withLock { if $0[generation] == nil { $0[generation] = buffer.startSample } }
            observedCounts.withLock { $0[generation, default: 0] += 1 }
        }

        // Play, seek mid-stream, and confirm audio flushes and resumes at the new timestamp.
        await player.play()
        try await player.seek(CMTime(seconds: 0.45, preferredTimescale: 1_000_000))
        let postSeekGen = await player.clock.generation
        try await waitForTimeline {
            observedStarts.withLock { $0[postSeekGen] != nil }
                && observedCounts.withLock { ($0[postSeekGen] ?? 0) >= 2 }
        }
        let resumedStart = try #require(observedStarts.withLock { $0[postSeekGen] })
        #expect(resumedStart >= 18_000 && resumedStart <= 26_000)

        // Rate change and pause -> resume keep delivering audio cleanly.
        await player.setRate(1.5)
        let beforePauseCount = observedCounts.withLock { $0[postSeekGen] ?? 0 }
        try await waitForTimeline { observedCounts.withLock { ($0[postSeekGen] ?? 0) > beforePauseCount } }
        await player.pause()
        #expect(player.playbackState == .paused)
        await player.play()
        #expect(player.playbackState == .playing)
        let afterResumeCount = observedCounts.withLock { $0[postSeekGen] ?? 0 }
        try await waitForTimeline { observedCounts.withLock { ($0[postSeekGen] ?? 0) > afterResumeCount } }
        await player.close()
    }
}
