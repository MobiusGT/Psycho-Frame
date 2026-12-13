import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import QuartzCore
@testable import PsychoFrame
import ReelCore
@testable import ReelEngine
import SwiftUI
import Testing

@Suite @MainActor struct LiveSubtitleTests {
    // MARK: - 1. Per-Instance Isolation, Disabled Zero-Cost & Zero REEL_HOME Writes

    @Test func disabledByDefaultAndZeroDiskPollutionAcrossConcurrentControllers() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.solidVideo(name: "isolation.mkv", width: 320, height: 180)
        let homeBefore = try Self.temporaryHomeContents()

        // Default configuration: M4 capabilities disabled and zero-cost.
        let disabled = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        try await disabled.open(.file(url))
        #expect(disabled.renderedSubtitleRects.isEmpty)
        #expect(await disabled.subtitleDiagnostics() == nil)
        #expect(await disabled.currentSubtitleBitmap() == nil)
        await #expect(throws: TimelineError.disabled(.inMemoryLibassHotReload)) {
            try await disabled.setLiveASSOverride(Self.simpleASS(text: "Blocked", colorBGR: "00FF00"))
        }
        await #expect(throws: TimelineError.disabled(.inMemoryLibassHotReload)) {
            try await disabled.registerFonts([.data(name: "x.ttf", data: Data([0, 1, 2, 3]))])
        }
        await disabled.close()

        // Two concurrent controllers with independent ASS_Library instances, scripts, and custom fonts.
        let customFontName = "PsychoFrameIsoMonoA"
        let customFontData = try await Self.makeRenamedTrueTypeFont(familyName: customFontName)

        let controllerA = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        let controllerB = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))

        async let openA: MediaInfo = controllerA.open(.file(url))
        async let openB: MediaInfo = controllerB.open(.file(url))
        _ = try await (openA, openB)

        // Register custom font ONLY on controllerA; controllerB must never see it.
        try await controllerA.registerFonts([.data(name: "\(customFontName).ttf", data: customFontData)])

        let scriptA = Self.simpleASS(
            text: "{\\an7\\pos(16,16)}MMM_AAA",
            fontName: customFontName,
            colorBGR: "00FF00",
            playRes: (320, 180)
        )
        let scriptB = Self.simpleASS(
            text: "{\\an3\\pos(304,164)}MMM_BBB",
            fontName: customFontName,
            colorBGR: "0000FF",
            playRes: (320, 180)
        )
        try await controllerA.setLiveASSOverride(scriptA, slot: .primary)
        try await controllerB.setLiveASSOverride(scriptB, slot: .primary)

        let imageA = try #require(await controllerA.currentSubtitleOverlayImage())
        let imageB = try #require(await controllerB.currentSubtitleOverlayImage())
        #expect(await Self.imageHash(imageA) != Self.imageHash(imageB))

        let diagA = try #require(await controllerA.subtitleDiagnostics())
        let diagB = try #require(await controllerB.subtitleDiagnostics())
        #expect(diagA.registeredFontCount == 1)
        #expect(diagB.registeredFontCount == 0)
        #expect(diagA.selectedFonts.contains { $0.localizedCaseInsensitiveContains(customFontName) })
        #expect(!diagB.selectedFonts.contains { $0.localizedCaseInsensitiveContains(customFontName) })

        // Verify spatial separation (top-left vs bottom-right) stayed isolated per instance.
        let rectA = try #require(controllerA.renderedSubtitleRects.first)
        let rectB = try #require(controllerB.renderedSubtitleRects.first)
        #expect(rectA.normalizedRect.midY < 0.4)
        #expect(rectB.normalizedRect.midY > 0.6)

        await controllerA.close()
        await controllerB.close()
        #expect(try Self.temporaryHomeContents() == homeBefore)
    }

    // MARK: - 2. Dual-Slot Zero-Reparse Swap, Karaoke \kf, Vector \p1/\p2, LayoutRes & Vertical CJK

    @Test func dualSlotZeroReparseSwapKaraokeVectorDrawingsAndVerticalCJK() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.solidVideo(name: "fansub.mkv", width: 640, height: 360, duration: 2)

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects, .offClockFrameCapture],
            audioOutputEnabled: false
        ))
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        layer.contentsScale = 1.0
        controller.attach(subtitleLayer: layer)
        try await controller.open(.file(url))

        let primaryScript = Self.simpleASS(
            text: "{\\an8\\pos(320,40)}ORIGINAL TIMING",
            fontSize: 40,
            colorBGR: "00FF00",
            playRes: (640, 360)
        )
        let secondaryScript = Self.simpleASS(
            text: "{\\an2\\pos(320,320)}SUGGESTED TIMING",
            fontSize: 40,
            colorBGR: "FF0000",
            playRes: (640, 360)
        )

        try await controller.setLiveASSOverride(primaryScript, slot: .primary)
        try await controller.setLiveASSOverride(secondaryScript, slot: .secondary)
        #expect(controller.activeLiveASSSlot == .primary)

        let diagInitial = try #require(await controller.subtitleDiagnostics())
        #expect(diagInitial.liveParseCount == 2)

        let primaryImg = try #require(await controller.currentSubtitleOverlayImage())
        let primaryHash = await Self.imageHash(primaryImg)
        let primaryRect = try #require(controller.renderedSubtitleRects.first)
        #expect(primaryRect.normalizedRect.midY < 0.35)
        let layerContentsPrimary = try #require(layer.sublayers?.first?.contents)

        // Swap to .secondary: zero re-parsing, immediate pixel + layer + rect change on same paused frame.
        await controller.setActiveLiveASSSlot(.secondary)
        #expect(controller.activeLiveASSSlot == .secondary)
        let diagAfterSwap = try #require(await controller.subtitleDiagnostics())
        #expect(diagAfterSwap.liveParseCount == 2)

        let secondaryImg = try #require(await controller.currentSubtitleOverlayImage())
        let secondaryHash = await Self.imageHash(secondaryImg)
        #expect(secondaryHash != primaryHash)
        let secondaryRect = try #require(controller.renderedSubtitleRects.first)
        #expect(secondaryRect.normalizedRect.midY > 0.65)
        let layerContentsSecondary = try #require(layer.sublayers?.first?.contents)
        #expect(layerContentsPrimary as AnyObject !== layerContentsSecondary as AnyObject)

        // Swap back to .primary: still zero re-parsing and identical pixels restored.
        await controller.setActiveLiveASSSlot(.primary)
        let diagAfterBack = try #require(await controller.subtitleDiagnostics())
        #expect(diagAfterBack.liveParseCount == 2)
        let primaryAgain = try #require(await controller.currentSubtitleOverlayImage())
        #expect(await Self.imageHash(primaryAgain) == primaryHash)

        // Karaoke \kf sweep progression across timestamps (blue secondary swept to red primary).
        let karaokeScript = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 640
        PlayResY: 360

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Kara,Helvetica Neue,64,&H000000FF,&H00FF0000,&H00000000,&H00000000,1,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:02.00,Kara,,0,0,0,,{\\an5\\pos(320,180)\\kf100}WWWWWWWW
        """
        try await controller.setLiveASSOverride(karaokeScript, slot: .primary)
        let kEarly = try await controller.captureFrame(atMs: 100, includeSubtitles: true)
        let kMid = try await controller.captureFrame(atMs: 500, includeSubtitles: true)
        let kLate = try await controller.captureFrame(atMs: 950, includeSubtitles: true)
        let redEarly = await Self.countRedDominantPixels(kEarly)
        let redMid = await Self.countRedDominantPixels(kMid)
        let redLate = await Self.countRedDominantPixels(kLate)
        #expect(redMid > redEarly, "Expected karaoke sweep red pixels to grow: early=\(redEarly), mid=\(redMid)")
        #expect(redLate > redMid, "Expected karaoke sweep red pixels to continue growing: mid=\(redMid), late=\(redLate)")

        // Vector drawings (\p1 and \p2) + LayoutResX/LayoutResY fidelity.
        let vectorP1 = Self.simpleASS(
            text: "{\\an7\\pos(40,30)\\p1\\bord0\\shad0\\c&H00FF00&}m 0 0 l 120 0 120 60 0 60{\\p0}",
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(vectorP1, slot: .primary)
        let vecRect = try #require(controller.renderedSubtitleRects.first)
        #expect(abs(vecRect.videoRect.minX - 40) <= 1)
        #expect(abs(vecRect.videoRect.minY - 30) <= 1)
        #expect(abs(vecRect.videoRect.width - 120) <= 2)
        #expect(abs(vecRect.videoRect.height - 60) <= 2)

        // \p2 scales drawing coordinates by 1/2 (240x120 in \p2 == 120x60 in PlayRes pixels).
        let vectorP2 = Self.simpleASS(
            text: "{\\an7\\pos(40,30)\\p2\\bord0\\shad0\\c&H00FF00&}m 0 0 l 240 0 240 120 0 120{\\p0}",
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(vectorP2, slot: .primary)
        let vecP2Rect = try #require(controller.renderedSubtitleRects.first)
        #expect(abs(vecP2Rect.videoRect.width - 120) <= 2)
        #expect(abs(vecP2Rect.videoRect.height - 60) <= 2)

        // LayoutResX half of PlayResX widens glyph horizontal aspect relative to default square LayoutRes.
        let standardLayout = Self.simpleASS(text: "{\\an5\\pos(320,180)}HELLO", fontSize: 48, playRes: (640, 360))
        let anamorphicLayout = Self.simpleASS(
            text: "{\\an5\\pos(320,180)}HELLO",
            fontSize: 48,
            playRes: (640, 360),
            layoutRes: (320, 360)
        )
        try await controller.setLiveASSOverride(standardLayout, slot: .primary)
        let stdWidth = try #require(controller.renderedSubtitleRects.first?.videoRect.width)
        try await controller.setLiveASSOverride(anamorphicLayout, slot: .primary)
        let wideWidth = try #require(controller.renderedSubtitleRects.first?.videoRect.width)
        #expect(wideWidth > stdWidth * 1.4, "Expected LayoutResX=320 to stretch text horizontally: \(wideWidth) vs \(stdWidth)")

        // Vertical Japanese typesetting (@-prefixed CJK font, \frz-90, explicit \pos(560, 180)).
        let verticalCJK = Self.simpleASS(
            text: "{\\an5\\pos(560,180)\\frz-90}縦書き字幕テスト",
            fontName: "@Hiragino Sans GB",
            fontSize: 32,
            colorBGR: "FFFFFF",
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(verticalCJK, slot: .primary)
        let cjkRect = try #require(controller.renderedSubtitleRects.first)
        let cjkDiag = try #require(await controller.subtitleDiagnostics())
        #expect(cjkDiag.missingGlyphs == 0)
        #expect(cjkRect.videoRect.height > cjkRect.videoRect.width * 2.0, "Expected vertical column rect, got \(cjkRect.videoRect)")
        #expect(abs(cjkRect.normalizedRect.midX - (560.0 / 640.0)) < 0.08)

        await controller.close()
    }

    // MARK: - 3. Dynamic Font Registration (.data / .fileURL), clearRegisteredFonts & MKV Font Attachments

    @Test func dynamicFontRegistrationClearAndEmbeddedMKVFontAttachments() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let userFontName = "PsychoFrameDynFont"
        let userFontData = try await Self.makeRenamedTrueTypeFont(familyName: userFontName)
        let userFontURL = fixtures.directory.appending(path: "\(userFontName).ttf")
        try userFontData.write(to: userFontURL)

        let embeddedFontName = "PsychoFrameMKVFont"
        let embeddedFontData = try await Self.makeRenamedTrueTypeFont(familyName: embeddedFontName)
        let embeddedFontURL = fixtures.directory.appending(path: "\(embeddedFontName).ttf")
        try embeddedFontData.write(to: embeddedFontURL)

        let mkvURL = try await fixtures.make("with_font.mkv", [
            "-f", "lavfi", "-i", "color=c=black:s=480x270:r=24:d=1",
            "-attach", embeddedFontURL.path(percentEncoded: false),
            "-metadata:s:t:0", "mimetype=application/x-truetype-font",
            "-metadata:s:t:0", "filename=\(embeddedFontName).ttf",
            "-c:v", "ffv1"
        ])

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        try await controller.open(.file(mkvURL))

        let userFontScript = Self.simpleASS(
            text: "{\\an5\\pos(240,135)}iiiiiiMMMMMM",
            fontName: userFontName,
            fontSize: 44,
            playRes: (480, 270)
        )
        try await controller.setLiveASSOverride(userFontScript, slot: .primary)
        let fallbackImg = try #require(await controller.currentSubtitleOverlayImage())
        let fallbackHash = await Self.imageHash(fallbackImg)
        let diagBefore = try #require(await controller.subtitleDiagnostics())
        #expect(diagBefore.embeddedFontCount == 1)
        #expect(!diagBefore.selectedFonts.contains { $0.localizedCaseInsensitiveContains(userFontName) })

        // Register via .data: libass loads the custom monospace font and metrics/pixels change.
        try await controller.registerFonts([.data(name: "\(userFontName).ttf", data: userFontData)])
        let loadedImg = try #require(await controller.currentSubtitleOverlayImage())
        let loadedHash = await Self.imageHash(loadedImg)
        #expect(loadedHash != fallbackHash)
        let diagAfterData = try #require(await controller.subtitleDiagnostics())
        #expect(diagAfterData.registeredFontCount == 1)
        #expect(diagAfterData.selectedFonts.contains { $0.localizedCaseInsensitiveContains(userFontName) })

        // clearRegisteredFonts() removes custom font cleanly without crashing and reverts pixels.
        await controller.clearRegisteredFonts()
        let clearedImg = try #require(await controller.currentSubtitleOverlayImage())
        #expect(await Self.imageHash(clearedImg) == fallbackHash)
        let diagAfterClear = try #require(await controller.subtitleDiagnostics())
        #expect(diagAfterClear.registeredFontCount == 0)
        #expect(diagAfterClear.embeddedFontCount == 1)

        // Embedded MKV font attachment still works after clearRegisteredFonts().
        let mkvFontScript = Self.simpleASS(
            text: "{\\an5\\pos(240,135)}iiiiiiMMMMMM",
            fontName: embeddedFontName,
            fontSize: 44,
            playRes: (480, 270)
        )
        try await controller.setLiveASSOverride(mkvFontScript, slot: .primary)
        let diagMKV = try #require(await controller.subtitleDiagnostics())
        #expect(diagMKV.selectedFonts.contains { $0.localizedCaseInsensitiveContains(embeddedFontName) })

        // Register via .fileURL: matches .data output bit-identically.
        try await controller.setLiveASSOverride(userFontScript, slot: .primary)
        try await controller.registerFonts([.fileURL(userFontURL)])
        let fileURLImg = try #require(await controller.currentSubtitleOverlayImage())
        #expect(await Self.imageHash(fileURLImg) == loadedHash)

        await controller.close()
    }

    // MARK: - 4. Bounding Rects, \pos Tracking, View Mapping & Overlapping vs. Non-Overlapping Detection

    @Test func renderedSubtitleRectsTrackPosAndDetectOverlappingVsNonOverlappingCues() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.solidVideo(name: "rects.mkv", width: 640, height: 360)

        // When .subtitleBoundingRects is disabled, rects remain empty with zero publishing.
        let noRects = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride],
            audioOutputEnabled: false
        ))
        try await noRects.open(.file(url))
        try await noRects.setLiveASSOverride(Self.simpleASS(text: "{\\an5\\pos(160,90)}Hidden Rects", playRes: (640, 360)))
        #expect(noRects.renderedSubtitleRects.isEmpty)
        await noRects.close()

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        try await controller.open(.file(url))

        // Track \pos(160, 90) vs \pos(480, 270) and verify pure viewRect mapping under letterbox + zoom.
        try await controller.setLiveASSOverride(
            Self.simpleASS(text: "{\\an5\\pos(160,90)}TOP LEFT", fontSize: 36, playRes: (640, 360))
        )
        let topLeft = try #require(controller.renderedSubtitleRects.first)
        #expect(controller.renderedSubtitleRects.count == 1)
        #expect(abs(topLeft.normalizedRect.midX - 0.25) < 0.05)
        #expect(abs(topLeft.normalizedRect.midY - 0.25) < 0.05)
        #expect(abs(topLeft.videoRect.midX - 160) < 20)
        #expect(abs(topLeft.videoRect.midY - 90) < 20)

        let geometry = try #require(controller.viewportGeometry)
        let letterboxedContainer = CGSize(width: 640, height: 480) // 60 pt top/bottom letterbox bars
        let viewRect = topLeft.viewRect(in: letterboxedContainer, using: geometry)
        #expect(abs(viewRect.midX - 160) < 20)
        #expect(abs(viewRect.midY - (60 + 90)) < 20)

        try await controller.setLiveASSOverride(
            Self.simpleASS(text: "{\\an5\\pos(480,270)}BOTTOM RIGHT", fontSize: 36, playRes: (640, 360))
        )
        let bottomRight = try #require(controller.renderedSubtitleRects.first)
        #expect(abs(bottomRight.normalizedRect.midX - 0.75) < 0.05)
        #expect(abs(bottomRight.normalizedRect.midY - 0.75) < 0.05)

        // Two non-overlapping cues -> 2 disjoint rects.
        let nonOverlapping = Self.multiEventASS(
            events: [
                "{\\an8\\pos(320,30)}TOP SIGN",
                "{\\an2\\pos(320,330)}BOTTOM DIALOGUE",
            ],
            fontSize: 36,
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(nonOverlapping)
        #expect(controller.renderedSubtitleRects.count == 2)
        if controller.renderedSubtitleRects.count == 2 {
            let r0 = controller.renderedSubtitleRects[0]
            let r1 = controller.renderedSubtitleRects[1]
            #expect(!r0.videoRect.intersects(r1.videoRect))
            #expect(!r0.normalizedRect.intersects(r1.normalizedRect))
        }

        // Two overlapping cues (with outline) -> 2 intersecting rects.
        let overlapping = Self.multiEventASS(
            events: [
                "{\\an5\\pos(320,180)}FIRST CUE",
                "{\\an5\\pos(325,185)}SECOND CUE",
            ],
            fontSize: 40,
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(overlapping)
        #expect(controller.renderedSubtitleRects.count == 2)
        if controller.renderedSubtitleRects.count == 2 {
            let r0 = controller.renderedSubtitleRects[0]
            let r1 = controller.renderedSubtitleRects[1]
            #expect(r0.videoRect.intersects(r1.videoRect))
            #expect(r0.normalizedRect.intersects(r1.normalizedRect))
        }

        // Two overlapping borderless cues (\bord0\shad0) -> still 2 intersecting rects.
        let overlappingBorderless = Self.multiEventASS(
            events: [
                "{\\an5\\pos(320,180)\\bord0\\shad0}FIRST CUE",
                "{\\an5\\pos(322,182)\\bord0\\shad0}SECOND CUE",
            ],
            fontSize: 40,
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(overlappingBorderless)
        #expect(controller.renderedSubtitleRects.count == 2)
        if controller.renderedSubtitleRects.count == 2 {
            #expect(controller.renderedSubtitleRects[0].videoRect.intersects(controller.renderedSubtitleRects[1].videoRect))
        }

        await controller.close()
    }

    @Test func backgroundExactLandingReleasesPGSHold() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let pgs = fixtures.directory.appending(path: "scrub.sup")
        try await Self.writeSyntheticPGS(to: pgs, canvasWidth: 320, canvasHeight: 180, box: .init(x: 80, y: 120, width: 160, height: 30))
        let url = try await fixtures.make("scrub.mkv", [
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=2", "-i", pgs.path(percentEncoded: false),
            "-map", "0:v", "-map", "1:s", "-c:v", "ffv1", "-c:s", "copy"
        ])
        let engine = PlaybackEngine(configuration: .init(
            audioMode: .headless, preventsDisplaySleep: false, backgroundExactDelay: .milliseconds(10),
            discoversExternalSubtitles: false, prefetchesSubtitles: false
        ))
        _ = try await engine.open(url)
        await engine.selectSubtitle(.embedded(streamIndex: 1))
        let target = MediaTime.milliseconds(500)
        let scrub = try #require(await engine.seekAndWait(.scrub(target)))
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let report = await engine.lastReport, report.generation > scrub.generation,
               report.kind == .exact, !engine.subtitlePresenter.settingsSnapshot.holding { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await engine.lastReport?.kind == .exact)
        #expect(!engine.subtitlePresenter.settingsSnapshot.holding)
        _ = await engine.seekAndWait(.exact(target))
        #expect(!engine.subtitlePresenter.settingsSnapshot.holding)
        await engine.close()
    }

    // MARK: - 5. Independent Visibility (Embedded Text + PGS Bitmap vs. Live Override)

    @Test func independentSubtitleVisibilityForEmbeddedTextPGSBitmapAndLiveOverride() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let embeddedASS = Self.simpleASS(
            text: "{\\an8\\pos(320,30)}EMBEDDED ASS TRACK",
            fontSize: 36,
            colorBGR: "00FF00",
            playRes: (640, 360)
        )
        let assURL = try fixtures.write("embedded.ass", embeddedASS)
        let pgsURL = fixtures.directory.appending(path: "embedded.sup")
        try await Self.writeSyntheticPGS(to: pgsURL, canvasWidth: 640, canvasHeight: 360, box: PixelRect(x: 170, y: 270, width: 300, height: 50))

        let mkvURL = try await fixtures.make("embedded_subs.mkv", [
            "-f", "lavfi", "-i", "color=c=black:s=640x360:r=24:d=2",
            "-i", assURL.path(percentEncoded: false),
            "-i", pgsURL.path(percentEncoded: false),
            "-map", "0:v", "-map", "1:s", "-map", "2:s",
            "-c:v", "ffv1", "-c:s:0", "ass", "-c:s:1", "copy"
        ])

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects, .offClockFrameCapture],
            audioOutputEnabled: false
        ))
        try await controller.open(.file(mkvURL))
        let subTracks = try #require(controller.tracks?.subtitles)
        #expect(subTracks.count == 2)
        let textStreamIndex = try #require(subTracks.first(where: { $0.format == .ass }).flatMap {
            if case .embedded(let idx) = $0.id { return idx }
            return nil
        })
        let pgsStreamIndex = try #require(subTracks.first(where: { $0.format == .pgs }).flatMap {
            if case .embedded(let idx) = $0.id { return idx }
            return nil
        })

        // Invalid track throws TimelineError.invalidTrack.
        await #expect(throws: TimelineError.invalidTrack) {
            try await controller.selectSubtitleTrack(99)
        }

        // Load both embedded ASS track (top) and live ASS override (center).
        try await controller.selectSubtitleTrack(textStreamIndex)
        #expect(controller.selectedSubtitleTrackID == textStreamIndex)
        #expect(controller.tracks?.selectedSubtitle == .embedded(streamIndex: textStreamIndex))

        let liveScript = Self.simpleASS(
            text: "{\\an5\\pos(320,180)}LIVE OVERRIDE BUFFER",
            fontSize: 36,
            colorBGR: "FF00FF",
            playRes: (640, 360)
        )
        try await controller.setLiveASSOverride(liveScript, slot: .primary)

        // Both visible: 2 separate regions (embedded top + live center).
        let bothImg = try #require(await controller.currentSubtitleOverlayImage())
        let bothInk = await Self.countVisiblePixels(bothImg)
        #expect(controller.renderedSubtitleRects.count == 2)

        // Embedded only: hides live override without losing live track state.
        await controller.setSubtitleVisibility(embedded: true, liveOverride: false)
        let embeddedOnlyImg = try #require(await controller.currentSubtitleOverlayImage())
        let embeddedOnlyInk = await Self.countVisiblePixels(embeddedOnlyImg)
        #expect(embeddedOnlyInk > 0 && embeddedOnlyInk < bothInk)
        #expect(controller.renderedSubtitleRects.count == 1)
        #expect((controller.renderedSubtitleRects.first?.normalizedRect.midY ?? 1) < 0.35)

        // Live override only: hides embedded without unloading embedded track.
        await controller.setSubtitleVisibility(embedded: false, liveOverride: true)
        let liveOnlyImg = try #require(await controller.currentSubtitleOverlayImage())
        let liveOnlyInk = await Self.countVisiblePixels(liveOnlyImg)
        #expect(liveOnlyInk > 0 && liveOnlyInk < bothInk)
        #expect(controller.selectedSubtitleTrackID == textStreamIndex)
        #expect(controller.renderedSubtitleRects.count == 1)
        #expect(abs((controller.renderedSubtitleRects.first?.normalizedRect.midY ?? 0) - 0.5) < 0.15)

        // Both hidden: nothing rendered, tracks remain resident.
        await controller.setSubtitleVisibility(embedded: false, liveOverride: false)
        #expect(await controller.currentSubtitleBitmap() == nil)
        #expect(controller.renderedSubtitleRects.isEmpty)

        // Restore both immediately with zero reparse.
        await controller.setSubtitleVisibility(embedded: true, liveOverride: true)
        let restoredImg = try #require(await controller.currentSubtitleOverlayImage())
        #expect(await Self.imageHash(restoredImg) == Self.imageHash(bothImg))

        // Switch embedded track to PGS bitmap stream at t = 0.5 s (where synthetic PGS box is active).
        try await controller.seek(CMTime(value: 500, timescale: 1_000))
        try await controller.selectSubtitleTrack(pgsStreamIndex)
        #expect(controller.selectedSubtitleTrackID == pgsStreamIndex)
        await controller.setSubtitleVisibility(embedded: true, liveOverride: false)
        let pgsOnlyImg = try #require(await controller.currentSubtitleOverlayImage())
        #expect(await Self.countVisiblePixels(pgsOnlyImg) > 5_000)
        let pgsRect = try #require(controller.renderedSubtitleRects.first)
        #expect(pgsRect.normalizedRect.midY > 0.7)

        // Toggling live override on alongside PGS bitmap keeps both isolated and composable.
        await controller.setSubtitleVisibility(embedded: false, liveOverride: true)
        let liveDuringPGS = try #require(await controller.currentSubtitleOverlayImage())
        #expect(await Self.imageHash(liveDuringPGS) != Self.imageHash(pgsOnlyImg))

        // Deselect embedded track cleanly while preserving live override.
        try await controller.selectSubtitleTrack(nil)
        #expect(controller.selectedSubtitleTrackID == nil)
        #expect(controller.tracks?.selectedSubtitle == .off)
        #expect(await controller.currentSubtitleBitmap() != nil)

        await controller.close()
    }

    // MARK: - 6. Coordinate Alignment (.mkvPixelCrop + .displayDAR vs .rawCoded + .storagePAR)

    @Test func coordinateAlignmentUnderPixelCropDARVsRawCodedPAR() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        // tracks() produces coded 160x96, PixelCrop (2,4,6,10) -> 144x90, SAR 4:3 -> display DAR 192x90.
        let url = try await fixtures.tracks()

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects, .offClockFrameCapture],
            audioOutputEnabled: false,
            viewportDisplayPolicy: ViewportDisplayPolicy(cropMode: .mkvPixelCrop, aspectMode: .displayDAR)
        ))
        let subtitleLayer = CALayer()
        subtitleLayer.frame = CGRect(x: 0, y: 0, width: 384, height: 240)
        subtitleLayer.contentsScale = 2.0
        subtitleLayer.isGeometryFlipped = true
        controller.attach(subtitleLayer: subtitleLayer)
        try await controller.open(.file(url))

        // Positioned sign centered at (96, 45) in 192x90 PlayRes space.
        let sign = Self.simpleASS(
            text: "{\\an5\\pos(96,45)\\p1\\bord0\\shad0\\c&H00FF00&}m 0 0 l 40 0 40 20 0 20{\\p0}",
            playRes: (192, 90)
        )
        try await controller.setLiveASSOverride(sign, slot: .primary)

        // Mode 1: .mkvPixelCrop + .displayDAR -> active video pixel space is 192x90.
        let darRect = try #require(controller.renderedSubtitleRects.first)
        #expect(abs(darRect.videoRect.midX - 96) <= 2)
        #expect(abs(darRect.videoRect.midY - 45) <= 2)
        #expect(abs(darRect.normalizedRect.midX - 0.5) < 0.03)
        #expect(abs(darRect.normalizedRect.midY - 0.5) < 0.03)

        let darGeometry = try #require(controller.viewportGeometry)
        let expectedDARViewRect = darRect.viewRect(in: subtitleLayer.bounds.size, using: darGeometry)
        let contentSublayer = try #require(subtitleLayer.sublayers?.first)
        #expect(!contentSublayer.isHidden)
        #expect(abs(contentSublayer.frame.midX - expectedDARViewRect.midX) <= 1.5)
        #expect(abs(contentSublayer.frame.midY - expectedDARViewRect.midY) <= 1.5)

        let darCapture = try await controller.captureFrame(atMs: 500, includeSubtitles: true)
        #expect(darCapture.width == 192 && darCapture.height == 90)
        #expect(await Self.pixelAt(darCapture, x: 96, y: 45).g > 220)

        // Mode 2: .rawCoded + .storagePAR -> active video pixel space is coded 160x96.
        controller.viewportDisplayPolicy = ViewportDisplayPolicy(cropMode: .rawCoded, aspectMode: .storagePAR)
        await controller.subtitleRefreshTask?.value
        let rawRect = try #require(controller.renderedSubtitleRects.first)
        #expect(abs(rawRect.videoRect.midX - 80) <= 2)
        #expect(abs(rawRect.videoRect.midY - 48) <= 2)
        #expect(abs(rawRect.normalizedRect.midX - 0.5) < 0.03)
        #expect(abs(rawRect.normalizedRect.midY - 0.5) < 0.03)

        let rawCapture = try await controller.captureFrame(atMs: 500, includeSubtitles: true)
        #expect(rawCapture.width == 160 && rawCapture.height == 96)
        #expect(await Self.pixelAt(rawCapture, x: 80, y: 48).g > 220)

        // Instantly hideable in rawCoded mode.
        await controller.setSubtitleVisibility(embedded: false, liveOverride: false)
        #expect(contentSublayer.isHidden)
        #expect(controller.renderedSubtitleRects.isEmpty)

        await controller.close()
    }

    // MARK: - 7. Off-Clock captureFrame(atMs:includeSubtitles:) Leaves Live Playhead Untouched

    @Test func offClockCaptureCompositesActiveSubtitlesWithoutDisturbingPlayhead() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.solidVideo(name: "offclock.mkv", width: 320, height: 180, duration: 2)

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.offClockFrameCapture, .liveASSOverride, .frameTap, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        try await controller.open(.file(url))
        let pausedFrame = try #require(await controller.stepFrame(by: 1))
        let clockBefore = controller.clock.currentTime
        let generationBefore = await controller.clock.generation
        let ringStatsBefore = controller.gopRingBufferStats

        // Cue active ONLY from 400 ms to 900 ms (not at paused frame ~41 ms).
        let primaryTimed = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,32,&H0000FF00,&H0000FF00,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.40,0:00:00.90,Default,,0,0,0,,{\\an5\\pos(160,90)\\p1}m 0 0 l 80 0 80 40 0 40{\\p0}
        """
        let secondaryTimed = primaryTimed.replacingOccurrences(of: "&H0000FF00", with: "&H00FF0000")
        try await controller.setLiveASSOverride(primaryTimed, slot: .primary)
        try await controller.setLiveASSOverride(secondaryTimed, slot: .secondary)

        // At paused frame (~41 ms), no cue is showing.
        #expect(controller.renderedSubtitleRects.isEmpty)

        // Capture off-clock at 600 ms without vs with subtitles.
        let plain = try await controller.captureFrame(atMs: 600, includeSubtitles: false)
        let withPrimary = try await controller.captureFrame(atMs: 600, includeSubtitles: true)
        #expect(await Self.imageHash(plain) != Self.imageHash(withPrimary))
        #expect(await Self.pixelAt(plain, x: 160, y: 90).g < 10)
        #expect(await Self.pixelAt(withPrimary, x: 160, y: 90).g > 220)

        // Swap to .secondary and capture at 600 ms: blue box instead of green.
        await controller.setActiveLiveASSSlot(.secondary)
        let withSecondary = try await controller.captureFrame(atMs: 600, includeSubtitles: true)
        #expect(await Self.imageHash(withSecondary) != Self.imageHash(withPrimary))
        #expect(await Self.pixelAt(withSecondary, x: 160, y: 90).b > 220)

        // Hide live override: includeSubtitles: true matches plain frame.
        await controller.setSubtitleVisibility(embedded: false, liveOverride: false)
        let withHidden = try await controller.captureFrame(atMs: 600, includeSubtitles: true)
        #expect(await Self.imageHash(withHidden) == Self.imageHash(plain))

        // Live playhead, generation, ring buffer, and paused frame must be completely untouched.
        #expect(controller.clock.currentTime == clockBefore)
        #expect(await controller.clock.generation == generationBefore)
        #expect(controller.gopRingBufferStats == ringStatsBefore)
        #expect(await controller.currentFrameSnapshot()?.lumaChecksum() == pausedFrame.lumaChecksum())
        #expect(controller.renderedSubtitleRects.isEmpty)

        await controller.close()
    }

    @Test func preOpenOverrideAndLiveSwapWhilePlayingUpdateOverlayCleanly() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.solidVideo(name: "playing_subs.mkv", width: 320, height: 180, duration: 2)

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        layer.contentsScale = 1.0
        controller.attach(subtitleLayer: layer)

        // Load scripts BEFORE opening media: must survive open() and render immediately.
        let primary = Self.simpleASS(text: "{\\an8\\pos(160,20)}LIVE PLAY A", fontSize: 28, colorBGR: "00FF00", playRes: (320, 180))
        let secondary = Self.simpleASS(text: "{\\an2\\pos(160,160)}LIVE PLAY B", fontSize: 28, colorBGR: "FF0000", playRes: (320, 180))
        try await controller.setLiveASSOverride(primary, slot: .primary)
        try await controller.setLiveASSOverride(secondary, slot: .secondary)

        try await controller.open(.file(url))
        #expect(controller.renderedSubtitleRects.count == 1)
        #expect((controller.renderedSubtitleRects.first?.normalizedRect.midY ?? 1) < 0.4)

        await controller.play()
        try await Task.sleep(for: .milliseconds(60))
        await controller.setActiveLiveASSSlot(.secondary)
        #expect(controller.activeLiveASSSlot == .secondary)
        #expect((controller.renderedSubtitleRects.first?.normalizedRect.midY ?? 0) > 0.6)
        let diag = try #require(await controller.subtitleDiagnostics())
        #expect(diag.liveParseCount == 2)

        await controller.pause()
        await controller.close()
        #expect(controller.renderedSubtitleRects.isEmpty)
        #expect(layer.sublayers?.first?.isHidden == true)
    }

    // MARK: - 9. M8A Stability: Zero Vertical Bounce & Bottom-to-Top Pop Regressions

    @Test func karaokeAndVaryingDescendersKeepSteadyBaselineWithoutImplicitActions() async throws {
        let engine = try await PsychoFrameSubtitleEngine.make(
            referenceWhiteNits: 203,
            activeSlot: .primary,
            visibility: SubtitleVisibility(embedded: true, liveOverride: true)
        )
        // Use a fractional Retina height matching PsychoFrameHarness (1180x720 -> 863 x 485.4375 at 2x).
        let containerSize = CGSize(width: 863, height: 485.4375)
        let backingScale: CGFloat = 2.0
        let container = CALayer()
        container.frame = CGRect(origin: .zero, size: containerSize)
        container.contentsScale = backingScale
        container.isGeometryFlipped = true
        let host = SubtitleOverlayHost(container: container, policy: SubtitleDynamicRangePolicy())

        // Implicit Core Animation transitions MUST be suppressed on subtitle layer updates.
        for key in ["frame", "position", "bounds", "contents", "hidden", "contentsScale", "opacity"] {
            #expect(host.contentLayer.action(forKey: key) is NSNull)
        }

        let geometry = ViewportGeometry(
            video: VideoGeometry(codedSize: VideoSize(width: 1920, height: 1080)),
            policy: .default,
            transform: .identity
        )
        let renderGeometry = SubtitleRenderGeometry.resolve(
            geometry: geometry,
            containerSize: containerSize,
            backingScale: backingScale
        )

        // 1) Multi-frame karaoke \kf sweep: vertical bounds must stay rock-steady across every frame.
        let karaokeASS = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,72,&H0000FFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,3,0,2,40,40,48,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:02.00,Default,,0,0,0,,{\\an2}{\\kf30}Ka{\\kf30}ra{\\kf30}o{\\kf30}ke {\\kf30}Sweep
        """
        try await engine.setLiveASSOverride(karaokeASS, slot: .primary)

        var karaokeFrames: [CGRect] = []
        for ms in stride(from: Int64(100), through: 1_200, by: 100) {
            let output = await engine.renderFrame(
                atMs: ms,
                geometry: renderGeometry,
                isVideoHDR: false,
                includeBoundingRects: true,
                allowCache: false
            )
            host.display(output, geometry: geometry)
            #expect(!host.contentLayer.isHidden)
            let frame = host.contentLayer.frame
            // Every edge must snap cleanly to the backing pixel grid (0.5 pt increments at 2x).
            for coord in [frame.minX, frame.maxX, frame.minY, frame.maxY] {
                #expect(abs(coord * backingScale - (coord * backingScale).rounded()) < 1e-6)
            }
            karaokeFrames.append(frame)
        }
        let firstKaraoke = try #require(karaokeFrames.first)
        for frame in karaokeFrames {
            #expect(frame.minY == firstKaraoke.minY)
            #expect(frame.maxY == firstKaraoke.maxY)
        }

        // 2) Varying-descender cues on the exact same \an2 baseline: top edge never bounces upward,
        //    and returning to identical text lands on the exact same pixel row.
        let descenderASS = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 1920
        PlayResY: 1080
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,72,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,3,0,2,40,40,48,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:00.40,Default,,0,0,0,,{\\an2}AAAA
        Dialogue: 0,0:00:00.40,0:00:00.80,Default,,0,0,0,,{\\an2}Aggg
        Dialogue: 0,0:00:00.80,0:00:01.20,Default,,0,0,0,,{\\an2}AAAA
        Dialogue: 0,0:00:01.20,0:00:01.60,Default,,0,0,0,,{\\an2}Aqqy
        Dialogue: 0,0:00:01.60,0:00:02.00,Default,,0,0,0,,{\\an2}AAAA
        """
        try await engine.setLiveASSOverride(descenderASS, slot: .primary)
        var descenderFrames: [CGRect] = []
        for ms in [Int64(200), 600, 1_000, 1_400, 1_800] {
            let output = await engine.renderFrame(
                atMs: ms,
                geometry: renderGeometry,
                isVideoHDR: false,
                includeBoundingRects: true,
                allowCache: false
            )
            host.display(output, geometry: geometry)
            let frame = host.contentLayer.frame
            for coord in [frame.minX, frame.maxX, frame.minY, frame.maxY] {
                #expect(abs(coord * backingScale - (coord * backingScale).rounded()) < 1e-6)
            }
            descenderFrames.append(frame)
        }
        // Identical cues return to exact same vertical bounds; descender cues keep cap-height locked.
        #expect(descenderFrames[0].minY == descenderFrames[2].minY)
        #expect(descenderFrames[0].maxY == descenderFrames[2].maxY)
        #expect(descenderFrames[0].minY == descenderFrames[4].minY)
        #expect(descenderFrames[0].maxY == descenderFrames[4].maxY)
        #expect(abs(descenderFrames[1].minY - descenderFrames[0].minY) <= 0.5)
        #expect(abs(descenderFrames[3].minY - descenderFrames[0].minY) <= 0.5)
        // All bottom-aligned cues stay strictly in the bottom third of the viewport.
        for frame in descenderFrames {
            #expect(frame.minY > containerSize.height * 0.65)
            #expect(frame.maxY <= containerSize.height)
        }
    }

    @Test func embeddedMKVBottomAlignedSubtitlesNeverPopToTopInViewport() async throws {
        // 1) Unit-check embedded text normalization: uniform shiftOrigin, deduplication, and ReadOrder.
        let rawEvents = [
            SubtitleTextEvent(start: .milliseconds(0), end: .milliseconds(500), fields: "0,,Default,,0,0,0,,Line One\r\n"),
            SubtitleTextEvent(start: .milliseconds(0), end: .milliseconds(500), fields: "0,,Default,,0,0,0,,Line One"),
            SubtitleTextEvent(start: .milliseconds(500), end: .milliseconds(1_000), fields: "0,,Default,,0,0,0,,Line Two")
        ]
        let normalized = ContainerSubtitleLoader.normalizeEmbeddedTextEvents(
            rawEvents,
            readOrders: [10, 10, 11],
            shiftOrigin: .milliseconds(83)
        )
        #expect(normalized.count == 2)
        // Both events shifted uniformly by 83ms so Line One ends cleanly before Line Two starts (no overlap).
        #expect(normalized[0].start == .zero)
        #expect(normalized[0].end == .milliseconds(417))
        #expect(normalized[1].start == .milliseconds(417))
        #expect(normalized[1].end == .milliseconds(917))
        #expect(normalized[0].readOrder == 10 && normalized[1].readOrder == 11)
        #expect(normalized[0].fields == "0,,Default,,0,0,0,,Line One")

        // 2) Full end-to-end embedded MKV (with B-frame non-zero origin) inside PsychoFrameViewport.
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let assScript = """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 640
        PlayResY: 360
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,44,&H0000FF00,&H0000FF00,&H00000000,&H80000000,1,0,0,0,100,100,0,0,1,2,0,2,20,20,16,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:00.50,Default,,0,0,0,,{\\an2}FIRST BOTTOM LINE
        Dialogue: 0,0:00:00.48,0:00:01.00,Default,,0,0,0,,{\\an2}OVERLAP BOTTOM LINE
        Dialogue: 0,0:00:01.00,0:00:01.50,Default,,0,0,0,,{\\an2}SECOND BOTTOM LINE
        Dialogue: 0,0:00:01.50,0:00:02.00,Default,,0,0,0,,{\\an2}THIRD BOTTOM LINE
        """
        let assURL = try fixtures.write("bottom_cues.ass", assScript)
        let mkvURL = try await fixtures.make("bottom_bframes.mkv", [
            "-f", "lavfi", "-i", "color=c=black:s=640x360:r=24:d=2",
            "-i", assURL.path(percentEncoded: false),
            "-map", "0:v", "-map", "1:s",
            "-c:v", "mpeg2video", "-bf", "2", "-c:s", "ass"
        ])

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        let hosting = NSHostingView(rootView: PsychoFrameViewport(controller: controller))
        hosting.sizingOptions = []
        hosting.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        hosting.layoutSubtreeIfNeeded()
        defer { withExtendedLifetime(hosting) {} }

        try await controller.open(.file(mkvURL))
        let surface = try #require(controller.viewportHost)
        let surfaceLayer = try #require(surface.layer)
        let overlay = try #require(controller.subtitleLayerHost?.container)
        let contentLayer = try #require(controller.subtitleLayerHost?.contentLayer)

        // Overlay must NOT double-flip inside the flipped ViewportHostView layer, and disables actions.
        #expect(surfaceLayer.isGeometryFlipped == true)
        #expect(overlay.contentsAreFlipped() == true)
        #expect(overlay.action(forKey: "frame") is NSNull)
        #expect(contentLayer.action(forKey: "frame") is NSNull)

        let subTrack = try #require(controller.mediaInfo?.streams.first { $0.kind == .subtitle })
        try await controller.selectSubtitleTrack(subTrack.index)

        // Verify across every cue (including the slight overlap at 0.49s and back-to-back at 1.00s).
        for ms in [120, 350, 490, 700, 1_050, 1_300, 1_700] {
            try await controller.seek(CMTime(value: Int64(ms), timescale: 1_000))
            await controller.subtitleRefreshTask?.value
            #expect(!contentLayer.isHidden)

            let videoRect = controller.videoContentRect
            let inSurface = overlay.convert(contentLayer.frame, to: surfaceLayer)
            // In top-down surface coordinates, bottom subtitles MUST sit in the lower half, never at top.
            #expect(inSurface.minY > videoRect.minY + videoRect.height * 0.50,
                    "Cue at \(ms)ms jumped upward: \(inSurface) in \(videoRect)")
            #expect(inSurface.maxY <= videoRect.maxY + 2.0)

            // Also verify actual Core Animation rendered pixels land strictly in the bottom half.
            let rendered = try #require(Self.renderTopDownLayer(surfaceLayer, width: 640, height: 360))
            let (topGreen, bottomGreen) = Self.countGreenPixelsTopVsBottom(rendered)
            #expect(bottomGreen > 50, "Expected visible bottom subtitle pixels at \(ms)ms")
            #expect(topGreen == 0, "Subtitle pixels leaked to top half at \(ms)ms: top=\(topGreen)")
        }

        // Also confirm standalone flipped vs unflipped CALayer hosts both keep bottom subtitles at bottom.
        let sampleOutput = try #require(controller.lastSubtitleOverlay)
        let geometry = try #require(controller.viewportGeometry)
        for flipped in [true, false] {
            let standalone = CALayer()
            standalone.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
            standalone.contentsScale = 1.0
            standalone.isGeometryFlipped = flipped
            let standaloneHost = SubtitleOverlayHost(container: standalone, policy: SubtitleDynamicRangePolicy())
            standaloneHost.display(sampleOutput, geometry: geometry)
            let frame = standaloneHost.contentLayer.frame
            if flipped {
                #expect(frame.minY > 180)
            } else {
                // In bottom-up CALayer coordinates, bottom of screen has small y (< 180).
                #expect(frame.maxY < 180)
            }
        }

        await controller.teardown()
    }

    // MARK: - Test Helpers

    private static func simpleASS(
        text: String,
        fontName: String = "Helvetica Neue",
        fontSize: Int = 36,
        colorBGR: String = "FFFFFF",
        playRes: (Int, Int) = (640, 360),
        layoutRes: (Int, Int)? = nil
    ) -> String {
        let layoutLines = layoutRes.map { "LayoutResX: \($0.0)\nLayoutResY: \($0.1)\n" } ?? ""
        return """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(playRes.0)
        PlayResY: \(playRes.1)
        \(layoutLines)ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,\(fontName),\(fontSize),&H00\(colorBGR),&H00\(colorBGR),&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,\(text)
        """
    }

    private static func multiEventASS(events: [String], fontSize: Int, playRes: (Int, Int)) -> String {
        let lines = events.map { "Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,\($0)" }.joined(separator: "\n")
        return """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(playRes.0)
        PlayResY: \(playRes.1)
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,\(fontSize),&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(lines)
        """
    }

    private static func temporaryHomeContents() throws -> [String]? {
        guard let path = ProcessInfo.processInfo.environment["REEL_HOME"],
              path.hasPrefix(URL.temporaryDirectory.path(percentEncoded: false)),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return try FileManager.default.contentsOfDirectory(atPath: path).sorted()
    }

    /// Clones `/System/Library/Fonts/Monaco.ttf` in memory and rewrites its OpenType `name` table
    /// to a unique test family name so `libass` can ONLY resolve it via `ass_add_font`.
    @concurrent
    private nonisolated static func makeRenamedTrueTypeFont(familyName: String) async throws -> Data {
        let baseData = try Data(contentsOf: URL(filePath: "/System/Library/Fonts/Monaco.ttf"))
        guard baseData.count >= 12 else { throw SubtitleError.emptyFontData(familyName) }
        func readU16(_ data: Data, at offset: Int) -> UInt16 {
            UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
        }
        func readU32(_ data: Data, at offset: Int) -> UInt32 {
            UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
        }
        func be16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xFF)]) }
        func be32(_ v: UInt32) -> Data {
            Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        func tableChecksum(_ data: Data) -> UInt32 {
            var sum: UInt32 = 0
            var i = 0
            while i + 4 <= data.count {
                let w = UInt32(data[i]) << 24 | UInt32(data[i + 1]) << 16 | UInt32(data[i + 2]) << 8 | UInt32(data[i + 3])
                sum &+= w
                i += 4
            }
            if i < data.count {
                var w: UInt32 = 0
                for k in 0..<4 {
                    w = (w << 8) | UInt32(i + k < data.count ? data[i + k] : 0)
                }
                sum &+= w
            }
            return sum
        }

        let sfntVersion = readU32(baseData, at: 0)
        let numTables = Int(readU16(baseData, at: 4))
        let nameTag: UInt32 = 0x6E61_6D65 // "name"
        let headTag: UInt32 = 0x6865_6164 // "head"

        var tables: [(tag: UInt32, data: Data)] = []
        for idx in 0..<numTables {
            let entry = 12 + idx * 16
            let tag = readU32(baseData, at: entry)
            let offset = Int(readU32(baseData, at: entry + 8))
            let length = Int(readU32(baseData, at: entry + 12))
            guard offset + length <= baseData.count else { continue }
            var slice = Data(baseData[offset..<(offset + length)])
            if tag == headTag, slice.count >= 12 {
                slice.replaceSubrange(8..<12, with: Data([0, 0, 0, 0]))
            }
            if tag != nameTag {
                tables.append((tag, slice))
            }
        }

        // Build minimal Windows Unicode BMP (3, 1, 0x0409) name table.
        let records: [(UInt16, String)] = [
            (1, familyName),
            (2, "Regular"),
            (3, "PsychoFrameTest:\(familyName)"),
            (4, familyName),
            (6, familyName),
            (16, familyName),
            (17, "Regular"),
        ]
        var dir = Data()
        var strData = Data()
        for (nameID, text) in records {
            let utf16 = Data(text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
            dir.append(be16(3))
            dir.append(be16(1))
            dir.append(be16(0x0409))
            dir.append(be16(nameID))
            dir.append(be16(UInt16(utf16.count)))
            dir.append(be16(UInt16(strData.count)))
            strData.append(utf16)
        }
        var nameTable = Data()
        nameTable.append(be16(0))
        nameTable.append(be16(UInt16(records.count)))
        nameTable.append(be16(UInt16(6 + dir.count)))
        nameTable.append(dir)
        nameTable.append(strData)
        tables.append((nameTag, nameTable))
        tables.sort { $0.tag < $1.tag }

        var power = 1
        var entrySelector = 0
        while power * 2 <= tables.count {
            power *= 2
            entrySelector += 1
        }
        var output = Data()
        output.append(be32(sfntVersion))
        output.append(be16(UInt16(tables.count)))
        output.append(be16(UInt16(power * 16)))
        output.append(be16(UInt16(entrySelector)))
        output.append(be16(UInt16(tables.count * 16 - power * 16)))

        var offset = 12 + tables.count * 16
        var body = Data()
        var headOffset = 0
        for table in tables {
            if table.tag == headTag { headOffset = offset }
            let sum = tableChecksum(table.data)
            output.append(be32(table.tag))
            output.append(be32(sum))
            output.append(be32(UInt32(offset)))
            output.append(be32(UInt32(table.data.count)))
            body.append(table.data)
            let pad = (4 - table.data.count % 4) % 4
            if pad > 0 { body.append(Data(count: pad)) }
            offset += table.data.count + pad
        }
        output.append(body)
        if headOffset > 0, headOffset + 12 <= output.count {
            let adjustment: UInt32 = 0xB1B0_AFBA &- tableChecksum(output)
            output.replaceSubrange((headOffset + 8)..<(headOffset + 12), with: be32(adjustment))
        }
        return output
    }

    /// Writes a compact HDMV PGS `.sup` stream displaying one bright box from 0.25 s to 1.5 s.
    @concurrent
    private nonisolated static func writeSyntheticPGS(to url: URL, canvasWidth: Int, canvasHeight: Int, box: PixelRect) async throws {
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func be24(_ v: Int) -> [UInt8] { [UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func be32(_ v: Int) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func seg(_ type: UInt8, pts: Int, _ payload: [UInt8]) -> [UInt8] {
            [0x50, 0x47] + be32(pts) + be32(0) + [type] + be16(payload.count) + payload
        }
        let showPTS = Int(0.25 * 90_000)
        let clearPTS = Int(1.50 * 90_000)
        let wds = [UInt8(1), 0] + be16(box.x) + be16(box.y) + be16(box.width) + be16(box.height)
        var pcs = be16(canvasWidth) + be16(canvasHeight) + [0x10] + be16(0) + [0x80, 0x00, 0x00, 0x01]
        pcs += be16(0) + [0x00, 0x00] + be16(box.x) + be16(box.y)
        let pds: [UInt8] = [0x00, 0x00, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255]
        var rle: [UInt8] = []
        for _ in 0..<box.height {
            // One solid run of palette index 1 across box.width.
            rle += [0x00, UInt8(0xC0 | (box.width >> 8)), UInt8(box.width & 0xFF), 1, 0x00, 0x00]
        }
        let ods = be16(0) + [0x00, 0xC0] + be24(rle.count + 4) + be16(box.width) + be16(box.height) + rle
        let clearPCS = be16(canvasWidth) + be16(canvasHeight) + [0x10] + be16(1) + [0x00, 0x00, 0x00, 0x00]

        var stream: [UInt8] = []
        stream += seg(0x16, pts: showPTS, pcs)
        stream += seg(0x17, pts: showPTS, wds)
        stream += seg(0x14, pts: showPTS, pds)
        stream += seg(0x15, pts: showPTS, ods)
        stream += seg(0x80, pts: showPTS, [])
        stream += seg(0x16, pts: clearPTS, clearPCS)
        stream += seg(0x17, pts: clearPTS, wds)
        stream += seg(0x80, pts: clearPTS, [])
        try Data(stream).write(to: url)
    }

    private nonisolated static func rasterBGRA(_ image: CGImage) -> [UInt8] {
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: raw.baseAddress,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                  ) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return bytes
    }

    @concurrent
    private nonisolated static func imageHash(_ image: CGImage) async -> UInt64 {
        let bytes = rasterBGRA(image)
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return hash
    }

    @concurrent
    private nonisolated static func countVisiblePixels(_ image: CGImage) async -> Int {
        let bytes = rasterBGRA(image)
        var count = 0
        for idx in stride(from: 3, to: bytes.count, by: 4) where bytes[idx] > 16 {
            count += 1
        }
        return count
    }

    @concurrent
    private nonisolated static func countRedDominantPixels(_ image: CGImage) async -> Int {
        let bytes = rasterBGRA(image)
        var count = 0
        for idx in stride(from: 0, to: bytes.count, by: 4) {
            let b = bytes[idx]
            let g = bytes[idx + 1]
            let r = bytes[idx + 2]
            if r > 150, r > b &+ 60, r > g &+ 60 {
                count += 1
            }
        }
        return count
    }

    @concurrent
    private nonisolated static func pixelAt(_ image: CGImage, x: Int, y: Int) async -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let bytes = rasterBGRA(image)
        let offset = (y * image.width + x) * 4
        return (r: bytes[offset + 2], g: bytes[offset + 1], b: bytes[offset], a: bytes[offset + 3])
    }

    private static func renderTopDownLayer(_ layer: CALayer, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        layer.render(in: ctx)
        return ctx.makeImage()
    }

    private nonisolated static func countGreenPixelsTopVsBottom(_ image: CGImage) -> (top: Int, bottom: Int) {
        let bytes = rasterBGRA(image)
        let w = image.width
        let h = image.height
        let midY = h / 2
        var top = 0
        var bottom = 0
        for y in 0..<h {
            for x in 0..<w {
                let offset = (y * w + x) * 4
                let b = bytes[offset]
                let g = bytes[offset + 1]
                let r = bytes[offset + 2]
                let a = bytes[offset + 3]
                if a > 32, g > 140, g > r &+ 40, g > b &+ 40 {
                    if y < midY { top += 1 } else { bottom += 1 }
                }
            }
        }
        return (top, bottom)
    }
}

extension Fixtures {
    @concurrent
    func solidVideo(name: String, width: Int, height: Int, duration: Int = 1) async throws -> URL {
        try await make(name, [
            "-f", "lavfi", "-i", "color=c=black:s=\(width)x\(height):r=24:d=\(duration)",
            "-c:v", "ffv1"
        ])
    }
}
