import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import Metal
@testable import PsychoFrame
import QuartzCore
import ReelCore
@testable import ReelEngine
import SwiftUI
import Testing

// Serialized so parallel libx264/CARenderer/80 MiB high-bitrate fixture generation does not
// contend with the <5 ms cached GOP stepping latency tests under width-8 parallel runs.
@Suite(.serialized) struct MKVCropAndSubtitleBudgetTests {
    // MARK: - 1. Pure Matroska Uncropped PAR Unit Tests (mpv / IINA Parity)

    struct PARCase: Sendable {
        let name: String
        let header: MatroskaVideoGeometry.VideoTrackHeader
        let expected: Rational?
    }

    static let parCases: [PARCase] = [
        PARCase(
            name: "1080p letterbox crop with unadjusted DisplayWidth/Height keeps 1:1 PAR",
            header: .init(
                pixelWidth: 1_920, pixelHeight: 1_080,
                displayWidth: 1_920, displayHeight: 1_080,
                displayUnit: 0, cropTop: 140, cropBottom: 140
            ),
            expected: Rational(1, 1)
        ),
        PARCase(
            name: "1080p pillarbox crop with unadjusted DisplayWidth/Height keeps 1:1 PAR",
            header: .init(
                pixelWidth: 1_920, pixelHeight: 1_080,
                displayWidth: 1_920, displayHeight: 1_080,
                displayUnit: 0, cropLeft: 240, cropRight: 240
            ),
            expected: Rational(1, 1)
        ),
        PARCase(
            name: "720x480 anamorphic 16:9 DAR (DisplayUnit=3) keeps 32:27 PAR after overscan crop",
            header: .init(
                pixelWidth: 720, pixelHeight: 480,
                displayWidth: 16, displayHeight: 9,
                displayUnit: 3, cropLeft: 8, cropRight: 8
            ),
            expected: Rational(32, 27)
        ),
        PARCase(
            name: "720x480 anamorphic 853x480 pixels keeps 853:720 PAR after overscan crop",
            header: .init(
                pixelWidth: 720, pixelHeight: 480,
                displayWidth: 853, displayHeight: 480,
                displayUnit: 0, cropLeft: 8, cropRight: 8
            ),
            expected: Rational(853, 720)
        ),
        PARCase(
            name: "Omitted DisplayWidth/DisplayHeight under pixels unit keeps 1:1 PAR",
            header: .init(
                pixelWidth: 640, pixelHeight: 360,
                displayWidth: nil, displayHeight: nil,
                displayUnit: 0, cropTop: 40, cropBottom: 40
            ),
            expected: Rational(1, 1)
        ),
        PARCase(
            name: "Side-by-side stereo mode applies 2x width display multiplier",
            header: .init(
                pixelWidth: 1_920, pixelHeight: 1_080,
                displayWidth: 960, displayHeight: 1_080,
                displayUnit: 0, cropTop: 40, cropBottom: 40, stereoMode: 1
            ),
            expected: Rational(1, 1)
        ),
        PARCase(
            name: "Unknown DisplayUnit (4) returns nil so codecpar PAR is untouched",
            header: .init(
                pixelWidth: 1_920, pixelHeight: 1_080,
                displayWidth: 1_920, displayHeight: 1_080,
                displayUnit: 4, cropTop: 40, cropBottom: 40
            ),
            expected: nil
        ),
    ]

    @Test(arguments: parCases)
    func matroskaUncroppedPARMatchesMPV(_ testCase: PARCase) {
        let actual = MatroskaVideoGeometry.pixelAspectRatio(for: testCase.header)
        #expect(actual == testCase.expected, Comment(rawValue: testCase.name))
    }

    // MARK: - 2. Letterbox Crop MKV (Top/Bottom PixelCrop, Unadjusted DisplayWidth/Height)

    @Test @MainActor func letterboxCroppedMKVHasZeroStretchAndAlignedOverlays() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        // 640x360: top 40px RED, middle 280px GREEN, bottom 40px BLUE.
        // Unadjusted DisplayWidth=640, DisplayHeight=360 + PixelCropTop=40, PixelCropBottom=40.
        let url = try await Self.makeVerticalBandedMKV(
            in: fixtures,
            name: "letterbox.mkv",
            cropTop: 40,
            cropBottom: 40,
            displaySize: (640, 360)
        )

        // 1. MediaProber must preserve 1:1 PAR and report cropped 640x280 (16:7), NOT 16:9.
        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.codedSize == VideoSize(width: 640, height: 360))
        #expect(probe.pixelCrop == PixelCrop(top: 40, bottom: 40, left: 0, right: 0))
        #expect(probe.sampleAspectRatio == Rational(1, 1))
        #expect(probe.displaySize == VideoSize(width: 640, height: 280))
        #expect(probe.displayAspectRatio == Rational(16, 7))

        // 2. Mount controller in offscreen PsychoFrameViewport (640x360 container).
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects, .offClockFrameCapture],
            audioOutputEnabled: false,
            viewportDisplayPolicy: ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .displayDAR)
        ))
        let hosting = Self.makeOffscreenHost(PsychoFrameViewport(controller: controller), size: CGSize(width: 640, height: 360))
        defer { withExtendedLifetime(hosting) {} }

        try await controller.open(.file(url))
        let display = try #require(controller.displayLayer)
        let overlay = try #require(controller.subtitleLayerHost?.container)

        // Cropped 640x280 centered inside 640x360 -> y=[40, 320], zero vertical stretch into 640x360!
        let expectedCroppedRect = CGRect(x: 0, y: 40, width: 640, height: 280)
        #expect(controller.videoContentRect == expectedCroppedRect)
        #expect(display.frame == expectedCroppedRect)
        #expect(overlay.frame == expectedCroppedRect)

        // Safe-area overlay (5% title-safe inset of videoContentRect) stays anchored inside cropped rect.
        let titleSafe = expectedCroppedRect.insetBy(dx: expectedCroppedRect.width * 0.05, dy: expectedCroppedRect.height * 0.05)
        #expect(abs(titleSafe.minY - 54.0) < 1e-6)
        #expect(abs(titleSafe.maxY - 306.0) < 1e-6)

        // Render offscreen via CARenderer: cropped red/blue bars must be completely hidden,
        // active 640x280 interior must be pure green top-to-bottom.
        let surface = try #require(controller.viewportHost)
        let croppedRender = try await Self.renderHostingLayer(hosting, surface: surface)
        #expect(Self.isGreen(croppedRender.pixel(x: 320, y: 46)))
        #expect(Self.isGreen(croppedRender.pixel(x: 320, y: 180)))
        #expect(Self.isGreen(croppedRender.pixel(x: 320, y: 314)))
        // Letterbox margin outside videoContentRect has no video pixels (alpha 0 or black).
        let topMargin = croppedRender.pixel(x: 320, y: 10)
        #expect(topMargin.r < 20 && topMargin.g < 20 && topMargin.b < 20)

        // 3. Subtitle overlay & bounding rect alignment + zoom/pan transform alignment.
        let sign = LiveSubtitleTests.simpleASS(
            text: "{\\an5\\pos(320,140)\\p1\\bord0\\shad0\\c&HFFFFFF&}m 0 0 l 60 0 60 20 0 20{\\p0}",
            playRes: (640, 280)
        )
        try await controller.setLiveASSOverride(sign, slot: .primary)
        let subRect = try #require(controller.renderedSubtitleRects.first)
        #expect(abs(subRect.videoRect.midX - 320) <= 2)
        #expect(abs(subRect.videoRect.midY - 140) <= 2)
        #expect(abs(subRect.normalizedRect.midX - 0.5) < 0.03)
        #expect(abs(subRect.normalizedRect.midY - 0.5) < 0.03)

        // Off-clock captureFrame(at:includeSubtitles:) produces exact 640x280 with no red/blue bars.
        let capturedClean = try await controller.captureFrame(atMs: 200)
        #expect(capturedClean.width == 640 && capturedClean.height == 280)
        #expect(Self.isGreen(Self.pixelAt(capturedClean, x: 320, y: 4)))
        #expect(Self.isGreen(Self.pixelAt(capturedClean, x: 320, y: 275)))

        let capturedSub = try await controller.captureFrame(atMs: 200, includeSubtitles: true)
        #expect(capturedSub.width == 640 && capturedSub.height == 280)
        let capCenter = Self.pixelAt(capturedSub, x: 320, y: 140)
        #expect(capCenter.r > 200 && capCenter.g > 200 && capCenter.b > 200)

        // 4. .containerCrop + .storagePAR keeps square 640x280 pixels.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .storagePAR)
        #expect(controller.videoContentRect == expectedCroppedRect)

        // 5. Zoom/pan transforms and coordinate mappers align with cropped active region [40, 320).
        controller.viewportTransform = ViewportTransform(zoom: 2.0, pan: CGPoint(x: 30, y: -20))
        let zoomedRect = controller.videoContentRect
        #expect(abs(zoomedRect.width - 1_280) < 1e-5)
        #expect(abs(zoomedRect.height - 560) < 1e-5)
        #expect(controller.videoPixelToViewPoint(CGPoint(x: 320, y: 10), containerSize: CGSize(width: 640, height: 360)) == nil)
        let activeCenter = try #require(controller.videoPixelToViewPoint(CGPoint(x: 320, y: 180), containerSize: CGSize(width: 640, height: 360)))
        let roundTrip = try #require(controller.viewPointToVideoPixel(activeCenter, containerSize: CGSize(width: 640, height: 360)))
        #expect(abs(roundTrip.x - 320) < 1e-5 && abs(roundTrip.y - 180) < 1e-5)
        controller.viewportTransform = .identity

        // 6. .rawCoded reveals full 640x360 coded frame including red top and blue bottom bands!
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .rawCoded, aspectMode: .displayDAR)
        await controller.displayOverrideSyncTask?.value
        #expect(controller.videoContentRect == CGRect(x: 0, y: 0, width: 640, height: 360))
        let rawCapture = try await controller.captureFrame(atMs: 200)
        #expect(rawCapture.width == 640 && rawCapture.height == 360)
        #expect(Self.isRed(Self.pixelAt(rawCapture, x: 320, y: 10)))
        #expect(Self.isBlue(Self.pixelAt(rawCapture, x: 320, y: 350)))

        let rawRender = try await Self.renderHostingLayer(hosting, surface: surface)
        #expect(Self.isRed(rawRender.pixel(x: 320, y: 10)))
        #expect(Self.isBlue(rawRender.pixel(x: 320, y: 350)))

        await controller.teardown()
    }

    // MARK: - 3. Asymmetric Vertical Crop Inside Flipped PsychoFrameViewport

    @Test @MainActor func asymmetricTopCropHidesTopBandNotBottomBandInFlippedViewport() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        // 640x360: top 40px RED, middle 280px GREEN, bottom 40px BLUE.
        // Crop ONLY top=40, bottom=0 -> active 640x320 must show GREEN at top and BLUE at bottom!
        let url = try await Self.makeVerticalBandedMKV(
            in: fixtures,
            name: "asymmetric-top.mkv",
            cropTop: 40,
            cropBottom: 0,
            displaySize: (640, 360)
        )

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture],
            audioOutputEnabled: false,
            viewportDisplayPolicy: ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .displayDAR)
        ))
        let hosting = Self.makeOffscreenHost(PsychoFrameViewport(controller: controller), size: CGSize(width: 640, height: 320))
        defer { withExtendedLifetime(hosting) {} }

        try await controller.open(.file(url))
        #expect(controller.videoContentRect == CGRect(x: 0, y: 0, width: 640, height: 320))

        // Verify AVSampleBufferDisplayLayer inside flipped PsychoFrameViewport crops TOP (red),
        // keeping GREEN at top edge and BLUE at bottom edge.
        let surface = try #require(controller.viewportHost)
        let rendered = try await Self.renderHostingLayer(hosting, surface: surface)
        #expect(Self.isGreen(rendered.pixel(x: 320, y: 6)))
        #expect(Self.isBlue(rendered.pixel(x: 320, y: 314)))

        let captured = try await controller.captureFrame(atMs: 200)
        #expect(captured.width == 640 && captured.height == 320)
        #expect(Self.isGreen(Self.pixelAt(captured, x: 320, y: 6)))
        #expect(Self.isBlue(Self.pixelAt(captured, x: 320, y: 314)))

        await controller.teardown()
    }

    // MARK: - 4. Horizontal Pillarbox / Overscan Crop MKV (Left/Right PixelCrop)

    @Test @MainActor func pillarboxCroppedMKVNarrowsAspectRatioWithoutHorizontalStretch() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        // 640x360: left 80px RED, middle 480px GREEN, right 80px BLUE.
        // Unadjusted DisplayWidth=640, DisplayHeight=360 + PixelCropLeft=80, PixelCropRight=80 -> 480x360 (4:3).
        let url = try await Self.makeHorizontalBandedMKV(
            in: fixtures,
            name: "pillarbox.mkv",
            width: 640,
            height: 360,
            bandWidth: 80,
            cropLeft: 80,
            cropRight: 80,
            displayArgs: ["--set", "display-width=640", "--set", "display-height=360"]
        )

        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.codedSize == VideoSize(width: 640, height: 360))
        #expect(probe.pixelCrop == PixelCrop(top: 0, bottom: 0, left: 80, right: 80))
        #expect(probe.sampleAspectRatio == Rational(1, 1))
        #expect(probe.displaySize == VideoSize(width: 480, height: 360))
        #expect(probe.displayAspectRatio == Rational(4, 3))

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture],
            audioOutputEnabled: false,
            viewportDisplayPolicy: ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .displayDAR)
        ))
        let hosting = Self.makeOffscreenHost(PsychoFrameViewport(controller: controller), size: CGSize(width: 640, height: 360))
        defer { withExtendedLifetime(hosting) {} }

        try await controller.open(.file(url))
        // Centered 4:3 (480x360) inside 640x360 -> x=[80, 560], zero horizontal stretch!
        #expect(controller.videoContentRect == CGRect(x: 80, y: 0, width: 480, height: 360))

        let surface = try #require(controller.viewportHost)
        let rendered = try await Self.renderHostingLayer(hosting, surface: surface)
        #expect(Self.isGreen(rendered.pixel(x: 86, y: 180)))
        #expect(Self.isGreen(rendered.pixel(x: 554, y: 180)))

        let captured = try await controller.captureFrame(atMs: 200)
        #expect(captured.width == 480 && captured.height == 360)
        #expect(Self.isGreen(Self.pixelAt(captured, x: 4, y: 180)))
        #expect(Self.isGreen(Self.pixelAt(captured, x: 475, y: 180)))

        // Switching to .rawCoded restores full 640x360 revealing left RED and right BLUE bands.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .rawCoded, aspectMode: .displayDAR)
        await controller.displayOverrideSyncTask?.value
        #expect(controller.videoContentRect == CGRect(x: 0, y: 0, width: 640, height: 360))
        let rawCapture = try await controller.captureFrame(atMs: 200)
        #expect(rawCapture.width == 640 && rawCapture.height == 360)
        #expect(Self.isRed(Self.pixelAt(rawCapture, x: 20, y: 180)))
        #expect(Self.isBlue(Self.pixelAt(rawCapture, x: 620, y: 180)))

        await controller.teardown()
    }

    // MARK: - 5. Anamorphic 720x480 16:9 MKV With Overscan Crop Preserves Uncropped PAR

    @Test(arguments: [true, false])
    @MainActor func anamorphic720x480WithOverscanCropPreservesUncroppedPAR(useDisplayUnitDAR: Bool) async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let displayArgs: [String] = useDisplayUnitDAR
            ? ["--set", "display-unit=3", "--set", "display-width=16", "--set", "display-height=9"]
            : ["--set", "display-unit=0", "--set", "display-width=853", "--set", "display-height=480"]
        let url = try await Self.makeHorizontalBandedMKV(
            in: fixtures,
            name: useDisplayUnitDAR ? "anamorphic-dar.mkv" : "anamorphic-px.mkv",
            width: 720,
            height: 480,
            bandWidth: 8,
            cropLeft: 8,
            cropRight: 8,
            displayArgs: displayArgs
        )

        let expectedPAR = useDisplayUnitDAR ? Rational(32, 27) : Rational(853, 720)
        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.codedSize == VideoSize(width: 720, height: 480))
        #expect(probe.pixelCrop == PixelCrop(top: 0, bottom: 0, left: 8, right: 8))
        #expect(probe.sampleAspectRatio == expectedPAR)
        // Cropped width 704 * (32/27) = 834.37 -> DAR ~1.738 (strictly narrower than 16:9 = 1.778).
        let croppedDAR = try #require(probe.displayAspectRatio?.doubleValue)
        let expectedCroppedDAR = (704.0 * expectedPAR.doubleValue) / 480.0
        #expect(abs(croppedDAR - expectedCroppedDAR) < 1e-4)
        #expect(croppedDAR < 16.0 / 9.0 - 0.03)

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture],
            audioOutputEnabled: false,
            viewportDisplayPolicy: ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .displayDAR)
        ))
        controller.updateViewportContainerSize(CGSize(width: 1_000, height: 480))
        try await controller.open(.file(url))

        // .containerCrop + .displayDAR: width = 704 * PAR (NOT stretched back to 853.33).
        let expectedWidth = 704.0 * expectedPAR.doubleValue
        #expect(abs(controller.videoContentRect.width - expectedWidth) < 0.05)
        #expect(abs(controller.videoContentRect.height - 480.0) < 0.05)

        // .containerCrop + .storagePAR: square 704x480 pixels.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .storagePAR)
        #expect(abs(controller.videoContentRect.width - 704.0) < 0.05)
        #expect(abs(controller.videoContentRect.height - 480.0) < 0.05)

        // .rawCoded + .displayDAR: full uncropped 720 * PAR (~853.33 x 480 = 16:9).
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .rawCoded, aspectMode: .displayDAR)
        let fullDARWidth = 720.0 * expectedPAR.doubleValue
        #expect(abs(controller.videoContentRect.width - fullDARWidth) < 0.05)
        #expect(abs(controller.videoContentRect.height - 480.0) < 0.05)

        // .rawCoded + .storagePAR: full coded 720x480.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .rawCoded, aspectMode: .storagePAR)
        #expect(abs(controller.videoContentRect.width - 720.0) < 0.05)
        #expect(abs(controller.videoContentRect.height - 480.0) < 0.05)

        // Off-clock capture respects cropped PAR (834x480) without stretching back to 853x480.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .containerCrop, aspectMode: .displayDAR)
        let captured = try await controller.captureFrame(atMs: 200)
        #expect(captured.width == 834 && captured.height == 480)

        await controller.close()
    }

    // MARK: - 6. Omitted DisplayWidth/DisplayHeight MKV Preserves 1:1 PAR

    @Test func omittedDisplayDimensionsMKVPreservesSquarePAR() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await Self.makeVerticalBandedMKV(
            in: fixtures,
            name: "omitted-display.mkv",
            cropTop: 40,
            cropBottom: 40,
            displaySize: nil
        )
        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.codedSize == VideoSize(width: 640, height: 360))
        #expect(probe.pixelCrop == PixelCrop(top: 40, bottom: 40, left: 0, right: 0))
        #expect(probe.sampleAspectRatio == Rational(1, 1))
        #expect(probe.displaySize == VideoSize(width: 640, height: 280))
        #expect(probe.displayAspectRatio == Rational(16, 7))
    }

    // MARK: - 7. Dynamic Bitrate-Scaled Subtitle Look-Behind Byte Budget Unit Tests

    struct BudgetCase: Sendable {
        let name: String
        let bitRate: Int64?
        let fileSize: Int64?
        let duration: Double?
        let lookBehindSeconds: Double
        let isNetwork: Bool
        let expected: Int64
    }

    static let budgetCases: [BudgetCase] = [
        BudgetCase(
            name: "Low bitrate 5 Mbps clamps to 16 MiB floor",
            bitRate: 5_000_000, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: false,
            expected: EmbeddedSubtitleTrack.minLookBehindBytes
        ),
        BudgetCase(
            name: "35 Mbps Blu-ray remux scales dynamically above 16 MiB",
            bitRate: 35_000_000, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: false,
            expected: Int64(((35_000_000.0 / 8.0) * 8.5 * 1.25).rounded(.up))
        ),
        BudgetCase(
            name: "50 Mbps UHD remux scales dynamically below 96 MiB local ceiling",
            bitRate: 50_000_000, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: false,
            expected: Int64(((50_000_000.0 / 8.0) * 8.5 * 1.25).rounded(.up))
        ),
        BudgetCase(
            name: "Missing bit_rate falls back to fileSize / duration",
            bitRate: nil, fileSize: 24_000_000_000, duration: 5_400.0, lookBehindSeconds: 8.5, isNetwork: false,
            expected: Int64(((24_000_000_000.0 / 5_400.0) * 8.5 * 1.25).rounded(.up))
        ),
        BudgetCase(
            name: "Zero bit_rate falls back to fileSize / duration",
            bitRate: 0, fileSize: 18_000_000_000, duration: 3_600.0, lookBehindSeconds: 8.0, isNetwork: false,
            expected: Int64(((18_000_000_000.0 / 3_600.0) * 8.0 * 1.25).rounded(.up))
        ),
        BudgetCase(
            name: "Missing bit_rate and missing duration falls back to 16 MiB floor",
            bitRate: nil, fileSize: 24_000_000_000, duration: nil, lookBehindSeconds: 8.5, isNetwork: false,
            expected: EmbeddedSubtitleTrack.minLookBehindBytes
        ),
        BudgetCase(
            name: "Extreme 120 Mbps local remux clamps to 96 MiB local ceiling",
            bitRate: 120_000_000, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: false,
            expected: EmbeddedSubtitleTrack.maxLocalLookBehindBytes
        ),
        BudgetCase(
            name: "Extreme 120 Mbps SMB share clamps to 64 MiB network ceiling",
            bitRate: 120_000_000, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: true,
            expected: EmbeddedSubtitleTrack.maxNetworkLookBehindBytes
        ),
        BudgetCase(
            name: "Corrupt Int64.max bitrate clamps cleanly to ceiling without overflow",
            bitRate: Int64.max, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: false,
            expected: EmbeddedSubtitleTrack.maxLocalLookBehindBytes
        ),
        BudgetCase(
            name: "Corrupt Int64.max bitrate on SMB clamps cleanly to 64 MiB ceiling",
            bitRate: Int64.max, fileSize: nil, duration: nil, lookBehindSeconds: 8.5, isNetwork: true,
            expected: EmbeddedSubtitleTrack.maxNetworkLookBehindBytes
        ),
        BudgetCase(
            name: "Negative bitrate and NaN duration safely return 16 MiB floor",
            bitRate: -500, fileSize: 10_000_000, duration: .nan, lookBehindSeconds: 8.5, isNetwork: false,
            expected: EmbeddedSubtitleTrack.minLookBehindBytes
        ),
    ]

    @Test(arguments: budgetCases)
    func dynamicLookBehindByteBudgetMatchesSpec(_ testCase: BudgetCase) {
        let actual = EmbeddedSubtitleTrack.lookBehindByteBudget(
            containerBitRateBitsPerSecond: testCase.bitRate,
            fileSizeBytes: testCase.fileSize,
            durationSeconds: testCase.duration,
            lookBehindSeconds: testCase.lookBehindSeconds,
            isNetworkShare: testCase.isNetwork
        )
        #expect(actual == testCase.expected, Comment(rawValue: testCase.name))
    }

    // MARK: - 8. High-Bitrate Cold-Seek Subtitle Look-Behind Integration Test

    @Test @MainActor func highBitrateColdSeekDecodesLookBehindSubtitleAbove16MiB() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        // ~24.6 Mbps uncompressed 8ch 96 kHz 32-bit PCM audio + lightweight H.264 video (26s => ~80 MiB).
        // Keyframes every 2s (-g 50 at 25 fps): cold seek to 25.0s resets PacketStore to the 24.0s
        // keyframe, forcing EmbeddedSubtitleTrack backfill to seek to 16.0s (<= 25 - 8 = 17.0s).
        // Cue at 22.5s..25.8s sits ~19 MiB past 16.0s, so the old static 16 MiB cap misses it, while
        // the dynamic bitrate-scaled budget (~31 MiB) decodes it cleanly.
        let assScript = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,28,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:22.50,0:00:25.80,Default,,0,0,0,,{\\an5\\pos(160,90)\\p1\\bord0\\shad0\\c&HFFFFFF&}m 0 0 l 80 0 80 30 0 30{\\p0}
        """
        try fixtures.write("highbitrate.ass", assScript)
        let url = try await fixtures.make("highbitrate.mkv", [
            "-f", "lavfi", "-i", "color=c=0x102030:s=320x180:r=25:d=26",
            "-f", "lavfi", "-i", "anullsrc=r=96000:cl=7.1:d=26",
            "-i", "highbitrate.ass",
            "-map", "0:v", "-map", "1:a", "-map", "2:s",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "50", "-keyint_min", "50", "-sc_threshold", "0",
            "-c:a", "pcm_s32le", "-c:s", "copy",
            "-disposition:s:0", "default"
        ])

        // 1. Verify reader budget scales cleanly above 16 MiB and the old 16 MiB cap would miss the cue.
        let reader = try ReelEngine.MediaSource(url: url, trackLog: false)
        let dynamicBudget = EmbeddedSubtitleTrack.lookBehindByteBudget(for: reader)
        #expect(dynamicBudget > EmbeddedSubtitleTrack.minLookBehindBytes)

        let clippedOldPackets = try EmbeddedSubtitleTrack.window(
            in: reader, stream: 2, at: .milliseconds(25_000), origin: .zero,
            byteBudget: EmbeddedSubtitleTrack.minLookBehindBytes
        )
        #expect(clippedOldPackets.isEmpty)

        let dynamicPackets = try EmbeddedSubtitleTrack.window(
            in: reader, stream: 2, at: .milliseconds(25_000), origin: .zero
        )
        #expect(!dynamicPackets.isEmpty)

        // 2. Verify cancellation aborts window read immediately.
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let cancelReader = try ReelEngine.MediaSource(url: url, trackLog: false)
            return try EmbeddedSubtitleTrack.window(in: cancelReader, stream: 2, at: .milliseconds(25_000), origin: .zero)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        // 3. Verify live controller cold-seek (past 20s PacketStore read-ahead) + off-clock capture
        // both backfill and render the cue!
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture],
            audioOutputEnabled: false,
            embeddedSubtitlePolicy: .respectDefaultFlags
        ))
        try await controller.open(.file(url))
        #expect(controller.selectedSubtitleTrackID == 2)
        #expect(await controller.currentSubtitleBitmap() == nil)

        let clean = try await controller.captureFrame(atMs: 25_000, includeSubtitles: false)
        let captioned = try await controller.captureFrame(atMs: 25_000, includeSubtitles: true)
        #expect(!CFEqual(try #require(clean.dataProvider?.data), try #require(captioned.dataProvider?.data)))
        let subPx = Self.pixelAt(captioned, x: 160, y: 90)
        #expect(subPx.r > 200 && subPx.g > 200 && subPx.b > 200)

        try await controller.seek(CMTime(value: 25, timescale: 1))
        let demuxer = try #require(await controller.engine?.videoDemuxer)
        let storeStart = try #require(demuxer.store.storedRange?.lowerBound)
        #expect(storeStart > .milliseconds(22_500))
        let bitmap = try #require(await controller.currentSubtitleBitmap())
        #expect(bitmap.rect.width >= 60 && bitmap.rect.height >= 20)

        await controller.close()
    }

    // MARK: - Fixture & Offscreen Render Helpers

    private static func makeVerticalBandedMKV(
        in fixtures: Fixtures,
        name: String,
        cropTop: Int,
        cropBottom: Int,
        displaySize: (Int, Int)?
    ) async throws -> URL {
        // 640x360: y<40 RED (#FF0000), 40<=y<320 LIME (#00FF00), y>=320 BLUE (#0000FF) in true BT.709.
        let url = try await fixtures.make(name, [
            "-f", "lavfi", "-i", "nullsrc=s=640x360:r=25:d=0.5",
            "-vf", "format=rgb24,drawbox=x=0:y=0:w=640:h=360:color=0x00FF00:t=fill,"
                + "drawbox=x=0:y=0:w=640:h=40:color=0xFF0000:t=fill,"
                + "drawbox=x=0:y=320:w=640:h=40:color=0x0000FF:t=fill,scale=out_color_matrix=bt709,format=yuv420p",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25", "-bf", "0",
            "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709"
        ])
        var editArgs = [
            name, "--edit", "track:v1",
            "--set", "pixel-crop-top=\(cropTop)",
            "--set", "pixel-crop-bottom=\(cropBottom)"
        ]
        if let (dw, dh) = displaySize {
            editArgs += ["--set", "display-width=\(dw)", "--set", "display-height=\(dh)"]
        } else {
            editArgs += ["--delete", "display-width", "--delete", "display-height"]
        }
        try await fixtures.run("mkvpropedit", editArgs)
        return url
    }

    private static func makeHorizontalBandedMKV(
        in fixtures: Fixtures,
        name: String,
        width: Int,
        height: Int,
        bandWidth: Int,
        cropLeft: Int,
        cropRight: Int,
        displayArgs: [String]
    ) async throws -> URL {
        let rightX = width - bandWidth
        let url = try await fixtures.make(name, [
            "-f", "lavfi", "-i", "nullsrc=s=\(width)x\(height):r=25:d=0.5",
            "-vf", "format=rgb24,drawbox=x=0:y=0:w=\(width):h=\(height):color=0x00FF00:t=fill,"
                + "drawbox=x=0:y=0:w=\(bandWidth):h=\(height):color=0xFF0000:t=fill,"
                + "drawbox=x=\(rightX):y=0:w=\(bandWidth):h=\(height):color=0x0000FF:t=fill,scale=out_color_matrix=bt709,format=yuv420p",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25", "-bf", "0",
            "-color_range", "tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709"
        ])
        let editArgs = [
            name, "--edit", "track:v1",
            "--set", "pixel-crop-left=\(cropLeft)",
            "--set", "pixel-crop-right=\(cropRight)"
        ] + displayArgs
        try await fixtures.run("mkvpropedit", editArgs)
        return url
    }

    @MainActor
    private static func makeOffscreenHost<Content: View>(_ content: Content, size: CGSize) -> NSHostingView<Content> {
        let view = NSHostingView(rootView: content)
        view.sizingOptions = []
        view.frame = CGRect(origin: .zero, size: size)
        view.wantsLayer = true
        view.layoutSubtreeIfNeeded()
        return view
    }

    private struct RenderedSurface: Sendable {
        let width: Int
        let height: Int
        let bgra: [UInt8]

        /// Samples a visual top-left origin coordinate `(x, y)` from the Metal texture rendered by `CARenderer`.
        func pixel(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            // CARenderer outputs bottom-up rows into the MTLTexture for a root layer whose bounds are bottom-up.
            let texY = height - 1 - cy
            let offset = (texY * width + cx) * 4
            return (bgra[offset + 2], bgra[offset + 1], bgra[offset], bgra[offset + 3])
        }
    }

    /// Warms up CoreAnimation's Metal `CARenderer` pipeline off `@MainActor` using a private 1x1
    /// layer so subsequent `@MainActor` offscreen renders complete in ~1-2 ms without stalling
    /// latency-sensitive `@MainActor` tests in parallel suites.
    private static let warmRendererTask: Task<Void, Never> = Task.detached(priority: .utility) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 4, height: 4, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return }
        let dummy = CALayer()
        dummy.bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
        dummy.position = CGPoint(x: 2, y: 2)
        let renderer = CARenderer(
            mtlTexture: texture,
            options: [kCARendererColorSpace: colorSpace, kCARendererMetalCommandQueue: queue]
        )
        renderer.layer = dummy
        renderer.bounds = dummy.bounds
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
    }

    /// Renders an offscreen `PsychoFrameViewport`'s layer tree into a Metal texture with zero GUI windows.
    @MainActor
    private static func renderHostingLayer<Content: View>(
        _ hosting: NSHostingView<Content>,
        surface: ViewportHostView
    ) async throws -> RenderedSurface {
        await warmRendererTask.value
        hosting.layoutSubtreeIfNeeded()
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(120))
        let surfaceLayer = try #require(surface.layer)
        let w = max(1, Int(surface.bounds.width.rounded()))
        let h = max(1, Int(surface.bounds.height.rounded()))
        let previousSuper = surfaceLayer.superlayer
        let previousPosition = surfaceLayer.position
        let previousAnchor = surfaceLayer.anchorPoint
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.removeFromSuperlayer()
        surfaceLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        surfaceLayer.position = CGPoint(x: Double(w) / 2.0, y: Double(h) / 2.0)
        CATransaction.commit()
        defer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceLayer.removeFromSuperlayer()
            surfaceLayer.anchorPoint = previousAnchor
            surfaceLayer.position = previousPosition
            previousSuper?.addSublayer(surfaceLayer)
            CATransaction.commit()
        }
        return try await renderLayer(surfaceLayer, width: w, height: h)
    }

    @MainActor
    private static func renderLayer(_ root: CALayer, width w: Int, height h: Int) async throws -> RenderedSurface {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: desc))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let renderer = CARenderer(
            mtlTexture: texture,
            options: [kCARendererColorSpace: colorSpace, kCARendererMetalCommandQueue: queue]
        )
        renderer.layer = root
        renderer.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        CATransaction.flush()
        renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
        renderer.addUpdate(renderer.bounds)
        renderer.render()
        renderer.endFrame()
        let cmd = try #require(queue.makeCommandBuffer())
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            cmd.addCompletedHandler { _ in
                continuation.resume()
            }
            cmd.commit()
        }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return RenderedSurface(width: w, height: h, bgra: bytes)
    }

    private static func isRed(_ px: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)) -> Bool {
        px.r > 180 && px.g < 90 && px.b < 90
    }

    private static func isGreen(_ px: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)) -> Bool {
        px.g > 180 && px.r < 90 && px.b < 90
    }

    private static func isBlue(_ px: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)) -> Bool {
        px.b > 180 && px.r < 90 && px.g < 90
    }

    private static func pixelAt(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = max(1, image.width)
        let h = max(1, image.height)
        let cx = max(0, min(w - 1, x))
        let cy = max(0, min(h - 1, y))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let flags = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                      data: base, width: w, height: h, bitsPerComponent: 8,
                      bytesPerRow: w * 4, space: space, bitmapInfo: flags
                  ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let offset = (cy * w + cx) * 4
        return (bytes[offset + 2], bytes[offset + 1], bytes[offset], bytes[offset + 3])
    }
}
