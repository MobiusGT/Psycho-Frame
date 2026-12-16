import AVFoundation
import CoreMedia
import QuartzCore
@testable import PsychoFrame
import Testing

@Suite @MainActor struct HDROutputTests {
    private static let whiteBoxASS = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 320
    PlayResY: 180

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Helvetica Neue,32,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,{\\an5\\pos(160,90)\\p1}m 0 0 l 64 0 64 32 0 32{\\p0}
    """

    @Test(arguments: [true, false])
    func layerPolicyMapsToggleToDynamicRangeAndToneMapping(enabled: Bool) {
        let policy = HDROutputLayerPolicy(hdrOutputEnabled: enabled)
        let layer = AVSampleBufferDisplayLayer()
        policy.apply(to: layer)
        #expect(layer.preferredDynamicRange == (enabled ? .high : .standard))
        #expect(layer.toneMapMode == (enabled ? .automatic : .ifSupported))
        #expect(policy.preferredDynamicRange == layer.preferredDynamicRange)
        #expect(policy.toneMapMode == layer.toneMapMode)
    }

    @Test func configurationSeedsTheControllerAndAttachedLayers() {
        #expect(PsychoFrameConfiguration.default.hdrOutputEnabled)
        let defaultController = PsychoFrameController()
        #expect(defaultController.hdrOutputEnabled)
        #expect(defaultController.hdrOutputMode == .standardDynamicRange)

        let controller = PsychoFrameController(configuration: .init(hdrOutputEnabled: false))
        let layer = AVSampleBufferDisplayLayer()
        controller.attach(displayLayer: layer)
        #expect(!controller.hdrOutputEnabled)
        #expect(layer.preferredDynamicRange == .standard)
        #expect(layer.toneMapMode == .ifSupported)

        controller.hdrOutputEnabled = true
        #expect(layer.preferredDynamicRange == .high)
        #expect(layer.toneMapMode == .automatic)
    }

    @Test func hdr10ToggleAppliesLiveWhilePausedAndPlaying() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("hdr10_toggle.mp4", [
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=2",
            "-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-tag:v", "hvc1",
            "-x265-params",
            "log-level=error:pools=none:frame-threads=1:hdr-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:"
                + "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",
            "-color_range", "tv", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"
        ])
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .frameTap],
            audioOutputEnabled: false,
            subtitleReferenceWhiteNits: 100
        ))
        let layer = AVSampleBufferDisplayLayer()
        let subtitleLayer = CALayer()
        subtitleLayer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        controller.attach(displayLayer: layer)
        controller.attach(subtitleLayer: subtitleLayer)
        try await controller.open(.file(url))
        try await controller.setLiveASSOverride(Self.whiteBoxASS, slot: .primary)

        #expect(controller.hdrOutputMode == .extendedDynamicRange)
        #expect(layer.preferredDynamicRange == .high)
        #expect(controller.subtitleDynamicRangePolicy.isVideoHDR)
        #expect(controller.subtitleDynamicRangePolicy.linearLuminanceScale < 1)

        // Paused: the layer switches at once and the shown frame and clock stay where they were.
        try await controller.seek(CMTime(value: 1, timescale: 2))
        let state = controller.playbackState
        let shown = try #require(await controller.currentFrameSnapshot())
        let time = controller.clock.currentTime.seconds
        controller.hdrOutputEnabled = false
        #expect(layer.preferredDynamicRange == .standard)
        #expect(layer.toneMapMode == .ifSupported)
        #expect(controller.hdrOutputMode == .toneMappedToSDR)
        await controller.displayOverrideSyncTask?.value
        await controller.subtitleRefreshTask?.value
        let refreshed = try #require(await controller.currentFrameSnapshot())
        #expect(refreshed.pts == shown.pts)
        #expect(abs(controller.clock.currentTime.seconds - time) < 0.001)
        #expect(controller.playbackState == state)

        // Tone-mapped SDR output keeps subtitles at SDR white instead of dimming them for EDR.
        let policy = controller.subtitleDynamicRangePolicy
        #expect(!policy.isVideoHDR)
        #expect(policy.linearLuminanceScale == 1)
        #expect(controller.lastSubtitleOverlay?.dynamicRangePolicy == policy)
        #expect(subtitleLayer.preferredDynamicRange == .standard)
        #expect(subtitleLayer.contentsHeadroom == 1)

        // Playing: the toggle applies without interrupting playback.
        await controller.play()
        controller.hdrOutputEnabled = true
        #expect(layer.preferredDynamicRange == .high)
        #expect(layer.toneMapMode == .automatic)
        #expect(controller.playbackState == .playing)
        #expect(controller.subtitleDynamicRangePolicy.isVideoHDR)
        await controller.pause()

        // The setting is a viewer preference: it survives close and applies to the next session.
        controller.hdrOutputEnabled = false
        await controller.close()
        #expect(!controller.hdrOutputEnabled)
        #expect(controller.hdrOutputMode == .standardDynamicRange)
        try await controller.open(.file(url))
        #expect(controller.hdrOutputMode == .toneMappedToSDR)
        #expect(layer.preferredDynamicRange == .standard)
        controller.hdrOutputEnabled = true
        await controller.close()
        #expect(!controller.subtitleDynamicRangePolicy.isVideoHDR)
        #expect(controller.subtitleDynamicRangePolicy.linearLuminanceScale == 1)
    }

    @Test func sdrSourceIgnoresTheToggleAndColorOverrideDrivesTheMode() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("sdr_toggle.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=1",
            "-c:v", "ffv1", "-color_range", "tv", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709"
        ])
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture], audioOutputEnabled: false
        ))
        controller.attach(displayLayer: AVSampleBufferDisplayLayer())
        try await controller.open(.file(url))
        #expect(controller.hdrOutputMode == .standardDynamicRange)
        let overrides = controller.lastSyncedDisplayOverrides
        let before = try await controller.captureFrame(atMs: 250)

        controller.hdrOutputEnabled = false
        await controller.displayOverrideSyncTask?.value
        let after = try await controller.captureFrame(atMs: 250)
        #expect(controller.hdrOutputMode == .standardDynamicRange)
        #expect(controller.lastSyncedDisplayOverrides == overrides)
        #expect(!controller.subtitleDynamicRangePolicy.isVideoHDR)
        let beforePixels = try #require(before.dataProvider?.data)
        let afterPixels = try #require(after.dataProvider?.data)
        #expect(CFEqual(beforePixels, afterPixels))

        // A PQ override makes the stream HDR, so the toggle now chooses between tone mapping and EDR.
        controller.colorOverride = ColorOverride(transfer: .pq)
        #expect(controller.hdrOutputMode == .toneMappedToSDR)
        controller.hdrOutputEnabled = true
        #expect(controller.hdrOutputMode == .extendedDynamicRange)
        controller.colorOverride = ColorOverride(transfer: .hlg)
        let replacement = AVSampleBufferDisplayLayer()
        controller.attach(displayLayer: replacement)
        #expect(controller.subtitleDynamicRangePolicy.isVideoHDR)
        #expect(replacement.preferredDynamicRange == .high)
        controller.hdrOutputEnabled = false
        #expect(replacement.toneMapMode == .ifSupported)
        #expect(controller.sessionDisplayLayer?.preferredDynamicRange == .standard)
        #expect(!controller.subtitleDynamicRangePolicy.isVideoHDR)
        controller.colorOverride = nil
        #expect(controller.hdrOutputMode == .standardDynamicRange)
        await controller.close()
    }

    @Test func rawSoftwareDecodeKeepsPQAttachmentsUnderEitherSetting() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("pq_raw.mkv", [
            "-f", "lavfi", "-i",
            "color=c=gray:s=160x96:r=24:d=0.5,format=yuv420p10le,"
                + "setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=limited",
            "-c:v", "ffv1",
            "-color_range", "tv", "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc"
        ])
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTap], decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false, hdrOutputEnabled: false
        ))
        let layer = AVSampleBufferDisplayLayer()
        controller.attach(displayLayer: layer)
        try await controller.open(.file(url))
        #expect(controller.hdrOutputMode == .toneMappedToSDR)
        #expect(layer.preferredDynamicRange == .standard)
        let frame = try #require(await controller.currentFrameSnapshot())
        #expect(frame.decoderKind == .software)
        #expect(frame.effectiveColorMetadata.transferFunction == "smpte2084")

        controller.hdrOutputEnabled = true
        await controller.displayOverrideSyncTask?.value
        let onFrame = try #require(await controller.currentFrameSnapshot())
        #expect(controller.hdrOutputMode == .extendedDynamicRange)
        #expect(onFrame.effectiveColorMetadata == frame.effectiveColorMetadata)
        #expect(controller.deinterlaceMode == .off)
        await controller.close()
    }
}
