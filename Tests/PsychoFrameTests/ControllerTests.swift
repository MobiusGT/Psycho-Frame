import AVFoundation
import Foundation
@testable import PsychoFrame
@testable import ReelEngine
import Synchronization
import Testing

@Suite @MainActor struct ControllerTests {
    @Test func disabledByDefaultAndNoPlaybackCacheOrSidecars() async throws {
        let settings = PsychoFrameConfiguration(audioOutputEnabled: false)
        #expect(settings.enabledCapabilities.isEmpty)
        #expect(settings.decoderPolicy == .automatic)
        #expect(!settings.engineSettings.discoversExternalSubtitles)
        #expect(!settings.engineSettings.generatesThumbnails)
        #expect(!settings.engineSettings.prefetchesSubtitles)
        #expect(settings.engineSettings.environment.iinaWatchLaterDirectory == nil)
        #expect(settings.engineSettings.environment.forcedDecoder == nil)
        #expect(settings.engineSettings.environment.values["REEL_HOME"] == nil)
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.tracks()
        let before = try Self.temporaryHomeContents()
        let controller = PsychoFrameController(configuration: settings)
        controller.setFrameMetadataHandler { _ in Issue.record("Disabled callback ran") }
        try await controller.open(.file(url))
        let engine = try #require(controller.engine)
        #expect(await engine.videoObservation == nil)
        #expect(await engine.hasAudioOutput == false)
        #expect(await engine.thumbnailGenerator == nil)
        #expect(controller.tracks?.subtitles.count == 1)
        #expect(controller.tracks?.selectedSubtitle == .off)
        #expect(controller.activePipelineInfo == nil)
        #expect(controller.latestFrameMetadata == nil)
        let frame = try #require(await engine.lastLandedFrame())
        #expect(frame.details == nil)
        await controller.close()
        #expect(try Self.temporaryHomeContents() == before)
    }

    // Only inspect the verification harness's isolated temporary home, never a real Reel folder.
    private static func temporaryHomeContents() throws -> [String]? {
        guard let path = ProcessInfo.processInfo.environment["REEL_HOME"],
              path.hasPrefix(URL.temporaryDirectory.path(percentEncoded: false)),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return try FileManager.default.contentsOfDirectory(atPath: path).sorted()
    }

    @Test func concurrentPlayersKeepDecoderAndTelemetryIndependent() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("movie.mp4", [
            "-f", "lavfi", "-i", "testsrc2=size=320x192:rate=30000/1001:duration=2",
            "-c:v", "libx264", "-bf", "3", "-g", "30", "-video_track_timescale", "90000"
        ])
        let automatic = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.pipelineTelemetry, .frameTelemetry], audioOutputEnabled: false
        ))
        let software = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.rawInterlacedSoftwareDecode, .pipelineTelemetry], audioOutputEnabled: false
        ))
        async let first = automatic.open(.file(url))
        async let second = software.open(.file(url))
        async let inspected = PsychoFrameTools.probe(.file(url))
        let (hardware, raw, probe) = try await (first, second, inspected)
        #expect(probe.timebase == Rational(1, 90_000))
        #expect(probe.averageFrameRate == Rational(30_000, 1_001))
        #expect(hardware.videoDecoder == .hardware)
        #expect(automatic.activePipelineInfo?.isHardwareAccelerated == true)
        #expect(automatic.latestFrameMetadata?.duration?.rawPTS == 3_003)
        #expect(raw.videoDecoder == .software)
        #expect(software.activePipelineInfo?.decoderName == "h264")
        #expect(software.latestFrameMetadata == nil)
        let generation = await automatic.clock.generation
        try await software.seek(CMTime(value: 1, timescale: 1))
        #expect(await automatic.clock.generation == generation)
        #expect(await software.clock.generation > generation)
        #expect(await software.engine?.lastLandedFrame()?.presentationTime == CMTime(value: 87_087, timescale: 90_000))
        await software.close()
        #expect(automatic.activePipelineInfo?.isHardwareAccelerated == true)
        await automatic.close()
    }

    @Test func variableFrameIntervalsSurviveEnqueueAndSeek() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.vfr()
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTelemetry], decoderPolicy: .forceSoftwareRaw, audioOutputEnabled: false
        ))
        let received = Mutex<[FrameMetadata]>([])
        controller.setFrameMetadataHandler { metadata in received.withLock { $0.append(metadata) } }
        let layer = AVSampleBufferDisplayLayer()
        controller.attach(displayLayer: layer)
        try await controller.open(.file(url))
        #expect(controller.activePipelineInfo == nil)
        #expect(abs(controller.clock.currentTime.seconds) < 0.001)
        await controller.play()
        let deadline = ContinuousClock.now + .seconds(4)
        while received.withLock({ $0.count }) < 7, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.pause()
        let frames = received.withLock { Array($0.prefix(7)) }
        #expect(frames.map(\.pts.rawPTS) == [1_250, 1_290, 1_410, 1_450, 1_490, 1_650, 1_690])
        #expect(frames.map(\.pts.normalizedPTS) == [0, 40, 160, 200, 240, 400, 440])
        try await controller.seek(CMTime(value: 160, timescale: 1_000))
        let landed = try #require(await controller.engine?.lastLandedFrame())
        #expect(landed.presentationTime == CMTime(value: 1_410, timescale: 1_000))
        let timing = try landed.pixelBuffer.withUnsafeBuffer { buffer in
            let format = try VideoOutput.formatDescription(for: buffer)
            let sample = try VideoOutput.sampleBuffer(buffer, format: format, time: landed.presentationTime, duration: landed.duration)
            return CMSampleBufferGetPresentationTimeStamp(sample)
        }
        #expect(timing == frames.first(where: { $0.pts.normalizedPTS == 160 })?.pts.rawCMTime)
        #expect(abs(controller.clock.currentTime.seconds - 0.16) < 0.001)
        await controller.close()
    }

    @Test func reopeningOneLayerResetsStateAndRecoversAfterUnsupportedRawVideo() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let first = try await fixtures.vfr()
        let second = try await fixtures.interlaced()
        let unsupported = try await fixtures.make("gray.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=128x96:rate=24:duration=0.5", "-pix_fmt", "gray", "-c:v", "ffv1"
        ])
        let layer = AVSampleBufferDisplayLayer()
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.pipelineTelemetry], decoderPolicy: .forceSoftwareRaw, audioOutputEnabled: false
        ))
        controller.attach(displayLayer: layer)
        try await controller.open(.file(first))
        #expect(controller.activePipelineInfo?.decoderName == "ffv1")
        try await controller.open(.file(second))
        #expect(controller.activePipelineInfo?.decoderName == "mpeg2video")
        await #expect(throws: (any Error).self) { try await controller.open(.file(unsupported)) }
        #expect(controller.activePipelineInfo == nil)
        #expect(controller.mediaInfo == nil)
        #expect(controller.playbackState == .failed)
        try await controller.open(.file(first))
        #expect(controller.activePipelineInfo?.decoderName == "ffv1")
        await controller.close()
    }

    @Test func silentClockAndRateBoundaries() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let policy = SlowMotionAudioPolicy.muteBelow(0.5)
        #expect(policy.mutes(at: 0.25))
        #expect(!policy.mutes(at: 0.5))
        #expect(!SlowMotionAudioPolicy.pitchCorrected.mutes(at: 0.25))
        let player = PsychoFrameController(configuration: .init(
            audioOutputEnabled: false, slowMotionAudioPolicy: policy
        ))
        try await player.open(.file(await fixtures.tracks()))
        await player.setRate(0.1)
        await player.play()
        #expect(player.clock.effectiveRate == 0.25)
        let start = player.clock.currentTime
        let deadline = ContinuousClock.now + .seconds(2)
        while player.clock.currentTime <= start, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(player.clock.currentTime > start)
        await player.setRate(3)
        #expect(player.clock.effectiveRate == 2)
        #expect(await player.engine?.hasAudioOutput == false)
        await player.pause()
        #expect(player.clock.effectiveRate == 0)
        var times = player.clock.times(every: .milliseconds(2)).makeAsyncIterator()
        let time = try #require(await times.next())
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        #expect(abs(player.clock.time(atHostTime: host).seconds - time.seconds) < 0.001)
        await player.close()
        #expect(await times.next() == nil)
        #expect(player.playbackState == .idle)
    }
}
