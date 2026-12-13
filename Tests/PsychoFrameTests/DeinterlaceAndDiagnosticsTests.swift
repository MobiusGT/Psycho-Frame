import AVFoundation
import CoreVideo
import Foundation
@testable import PsychoFrame
@testable import ReelEngine
import Testing

@Suite @MainActor struct DeinterlaceAndDiagnosticsTests {
    @Test func systemMediaIsolationAndRawDeinterlaceDefaults() {
        let defaults = PsychoFrameConfiguration.default
        #expect(!defaults.integratesWithSystemMediaControls)
        #expect(!defaults.allowsPictureInPicture)
        #expect(defaults.deinterlaceMode == .off)
        #expect(!defaults.engineSettings.integratesWithSystemMediaControls)
        #expect(!defaults.engineSettings.allowsPictureInPicture)
        #expect(!defaults.engineSettings.preventsDisplaySleep)
        #expect(!defaults.engineSettings.deinterlaceEnabled)

        // .forceSoftwareRaw must enforce deinterlaceMode == .off initially even if .automatic was requested.
        let rawRequestedAuto = PsychoFrameConfiguration(
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false,
            deinterlaceMode: .automatic
        )
        #expect(rawRequestedAuto.deinterlaceMode == .off)
        #expect(!rawRequestedAuto.engineSettings.deinterlaceEnabled)

        // Explicit opt-in with automatic decoder enables deinterlaceMode == .automatic.
        let optInAuto = PsychoFrameConfiguration(
            decoderPolicy: .automatic,
            audioOutputEnabled: false,
            deinterlaceMode: .automatic
        )
        #expect(optInAuto.deinterlaceMode == .automatic)
        #expect(optInAuto.engineSettings.deinterlaceEnabled)
    }

    @Test func interlacedFixtureRespectsDeinterlaceModeOffVsAutomatic() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.interlaced()

        // Probed metadata reports interlaced field order so host apps can suggest enabling deinterlacing.
        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.fieldOrder == .topFirst)
        #expect(probe.isSourceInterlaced)

        // Default deinterlaceMode == .off preserves raw alternating combed rows [32, 210, 32, 210].
        let offController = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.frameTap, .frameTelemetry],
            audioOutputEnabled: false,
            deinterlaceMode: .off
        ))
        try await offController.open(.file(url))
        #expect(offController.deinterlaceMode == .off)
        #expect(offController.sourceFieldOrder == .topFirst)
        #expect(offController.isSourceInterlaced)
        #expect(offController.latestFrameMetadata?.isSourceInterlaced == true)
        #expect(offController.latestFrameMetadata?.fieldOrder == .topFirst)
        let rawSnap = try #require(await offController.currentFrameSnapshot())
        let rawComb = Self.combShare(rawSnap.pixelBuffer)
        #expect(rawComb > 0.25, "Expected strong raw combing when deinterlaceMode == .off, got \(rawComb)")

        // Runtime toggle to .automatic runs the GPU deinterlacer and removes combing.
        await offController.setDeinterlaceMode(.automatic)
        #expect(offController.deinterlaceMode == .automatic)
        let deinterlacedSnap = try #require(await offController.currentFrameSnapshot())
        let cleanComb = Self.combShare(deinterlacedSnap.pixelBuffer)
        #expect(cleanComb < rawComb / 5, "Expected combing drop when deinterlaceMode == .automatic: raw=\(rawComb), clean=\(cleanComb)")
        #expect(offController.isSourceInterlaced)
        await offController.close()
    }

    @Test func playbackDiagnosticsPopulatesOnlyWhenPipelineTelemetryEnabled() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("diag.mp4", [
            "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=30:duration=1",
            "-c:v", "libx264", "-g", "15"
        ])

        // Disabled path: diagnostics must remain nil.
        let disabled = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        try await disabled.open(.file(url))
        #expect(disabled.diagnostics == nil)
        #expect(disabled.activePipelineInfo == nil)
        await disabled.close()

        // Enabled path: diagnostics populates after open and tracks effectiveFPS during playback.
        let enabled = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.pipelineTelemetry],
            audioOutputEnabled: false
        ))
        try await enabled.open(.file(url))
        let initial = try #require(enabled.diagnostics)
        #expect(initial.droppedFrameCount == 0)
        #expect(initial.lastDecodeTimeMs >= 0)
        #expect(initial.avSyncOffsetMs.isFinite)

        await enabled.play()
        let deadline = ContinuousClock.now + .seconds(2)
        while (enabled.diagnostics?.effectiveFPS ?? 0) <= 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await enabled.pause()
        let running = try #require(enabled.diagnostics)
        #expect(running.effectiveFPS > 0)
        #expect(running.droppedFrameCount == 0)
        #expect(running.lastDecodeTimeMs >= 0)
        #expect(running.avSyncOffsetMs.isFinite)

        await enabled.close()
        #expect(enabled.diagnostics == nil)
    }

    private static func combShare(_ buffer: CVReadOnlyPixelBuffer) -> Double {
        guard let plane = FrameGrabber.lumaPlane(buffer) else { return 0 }
        let (width, height, values) = (plane.width, plane.height, plane.values)
        var combed = 0
        var counted = 0
        for row in 1..<(height - 1) {
            for col in 0..<width {
                let above = values[(row - 1) * width + col]
                let own = values[row * width + col]
                let below = values[(row + 1) * width + col]
                counted += 1
                if (own - above) * (own - below) > 0.08 * 0.08, abs(above - below) < 0.08 {
                    combed += 1
                }
            }
        }
        return Double(combed) / Double(max(counted, 1))
    }
}
