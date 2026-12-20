import CoreGraphics
import Foundation
import PsychoFrame
import Testing

struct ASSBitmapRasterizationTests {
    private static let size = VideoSize(width: 640, height: 360)
    private static let enabled = PsychoFrameConfiguration(enabledCapabilities: [.assBatchInspection])

    private static func makeScript(
        _ lines: [String],
        font: String = "Helvetica",
        outline: Double = 2,
        shadow: Double = 2,
        playResX: Int = 640,
        playResY: Int = 360
    ) -> ASSScriptSource {
        .string("""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(playResX)
        PlayResY: \(playResY)
        ScaledBorderAndShadow: yes

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,\(font),36,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,\(outline),\(shadow),2,20,20,20,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        \(lines.joined(separator: "\n"))

        """)
    }

    private static func dialogue(_ text: String, start: String = "0:00:01.00", end: String = "0:00:02.00", layer: Int = 0) -> String {
        "Dialogue: \(layer),\(start),\(end),Default,,0,0,0,,\(text)"
    }

    private static func collect(_ request: ASSBitmapRasterizationRequest) async throws -> [ASSRasterizedBitmapFrame] {
        var frames = [ASSRasterizedBitmapFrame]()
        for try await frame in PsychoFrameTools.rasterizeASSBitmaps(request) {
            frames.append(frame)
        }
        return frames
    }

    @Test func transparentCanvasGlyphPixelsAndActiveRegionClustering() async throws {
        // Simultaneous top sign (\an8) and bottom dialogue (\an2) with outline + shadow layers.
        let script = Self.makeScript([
            Self.dialogue(#"{\an8}Top Sign"#, start: "0:00:00.00", end: "0:00:02.00"),
            Self.dialogue(#"{\an2}Bottom Dialogue"#, start: "0:00:00.00", end: "0:00:02.00"),
        ], outline: 3, shadow: 3)

        let uncroppedRequest = ASSBitmapRasterizationRequest(
            script: script,
            canvasSize: Self.size,
            times: .seconds([1.0]),
            cropToTightBounds: false,
            pixelFormat: .premultipliedRGBA8,
            configuration: Self.enabled
        )
        let uncroppedFrames = try await Self.collect(uncroppedRequest)
        try #require(uncroppedFrames.count == 1)
        let full = uncroppedFrames[0]

        #expect(!full.isEmpty)
        #expect(full.canvasSize == Self.size)
        #expect(full.width == Self.size.width)
        #expect(full.height == Self.size.height)
        #expect(full.bytesPerRow == Self.size.width * 4)
        #expect(full.rgbaData.count == full.height * full.bytesPerRow)
        #expect(full.placementRect == CGRect(x: 0, y: 0, width: Self.size.width, height: Self.size.height))
        #expect(full.endTime == nil)
        #expect(full.endTimestamp == nil)

        // Corner background pixel (0, 0) must be completely transparent.
        #expect(Array(full.rgbaData[0..<4]) == [0, 0, 0, 0])

        // Middle vertical band between top sign and bottom dialogue must be transparent.
        let midOffset = (Self.size.height / 2) * full.bytesPerRow + (Self.size.width / 2) * 4
        #expect(full.rgbaData[midOffset + 3] == 0)

        // Rendered glyph pixels exist with alpha > 0.
        var opaqueCount = 0
        for offset in stride(from: 3, to: full.rgbaData.count, by: 4) where full.rgbaData[offset] > 0 {
            opaqueCount += 1
        }
        #expect(opaqueCount > 200)

        // Overlapping shadow/border/fill layers collapse into exactly 2 disjoint active regions.
        try #require(full.activeRegions.count == 2)
        let topRegion = full.activeRegions[0]
        let bottomRegion = full.activeRegions[1]
        #expect(!topRegion.intersects(bottomRegion))
        #expect(topRegion.maxY < CGFloat(Self.size.height) / 2)
        #expect(bottomRegion.minY > CGFloat(Self.size.height) / 2)
        let canvasBounds = CGRect(x: 0, y: 0, width: Self.size.width, height: Self.size.height)
        #expect(canvasBounds.contains(topRegion))
        #expect(canvasBounds.contains(bottomRegion))

        // Cropped mode computes an accurate integer-aligned tight placementRect inside canvasSize.
        let croppedRequest = ASSBitmapRasterizationRequest(
            script: script,
            canvasSize: Self.size,
            times: .seconds([1.0]),
            cropToTightBounds: true,
            pixelFormat: .premultipliedRGBA8,
            configuration: Self.enabled
        )
        let cropped = try #require(try await Self.collect(croppedRequest).first)
        #expect(!cropped.isEmpty)
        #expect(canvasBounds.contains(cropped.placementRect))
        #expect(cropped.width == Int(cropped.placementRect.width))
        #expect(cropped.height == Int(cropped.placementRect.height))
        #expect(cropped.bytesPerRow == cropped.width * 4)
        #expect(cropped.rgbaData.count == cropped.height * cropped.bytesPerRow)
        #expect(cropped.placementRect.minX > 0)
        #expect(cropped.placementRect.maxX < CGFloat(Self.size.width))
        #expect(cropped.activeRegions == full.activeRegions)
    }

    @Test func premultipliedVsStraightRGBA8Precision() async throws {
        // ASS BGR color &H3264C8& = RGB(200, 100, 50).
        // Test both medium translucency (\alpha&H80&, alpha ~127/255) and very low alpha (\alpha&HFA&, alpha 5/255)
        // to prove Float32 accumulation + single output quantization avoids 8-bit premultiplication rounding loss.
        let script = Self.makeScript([
            Self.dialogue(
                #"{\an7\pos(40,40)\1c&H3264C8&\1a&H80&\bord0\shad0\p1}m 0 0 l 40 0 40 20 0 20 0 0"#,
                start: "0:00:00.00",
                end: "0:00:01.00"
            ),
            Self.dialogue(
                #"{\an7\pos(40,40)\1c&H3264C8&\1a&HFA&\bord0\shad0\p1}m 0 0 l 40 0 40 20 0 20 0 0"#,
                start: "0:00:01.00",
                end: "0:00:02.00"
            ),
        ], outline: 0, shadow: 0)

        let premulFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: script,
                canvasSize: Self.size,
                times: .seconds([0.5, 1.5]),
                cropToTightBounds: true,
                pixelFormat: .premultipliedRGBA8,
                configuration: Self.enabled
            )
        )
        let straightFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: script,
                canvasSize: Self.size,
                times: .seconds([0.5, 1.5]),
                cropToTightBounds: true,
                pixelFormat: .straightRGBA8,
                configuration: Self.enabled
            )
        )
        try #require(premulFrames.count == 2)
        try #require(straightFrames.count == 2)

        for index in 0..<2 {
            let pm = premulFrames[index]
            let st = straightFrames[index]
            #expect(pm.pixelFormat == .premultipliedRGBA8)
            #expect(st.pixelFormat == .straightRGBA8)
            #expect(pm.placementRect == CGRect(x: 40, y: 40, width: 40, height: 20))
            #expect(st.placementRect == pm.placementRect)

            // Every premultiplied pixel satisfies R, G, B <= A.
            for offset in stride(from: 0, to: pm.rgbaData.count, by: 4) {
                let r = pm.rgbaData[offset]
                let g = pm.rgbaData[offset + 1]
                let b = pm.rgbaData[offset + 2]
                let a = pm.rgbaData[offset + 3]
                #expect(r <= a && g <= a && b <= a)
            }

            // Sample center pixel (20, 10) inside the 40x20 box.
            let center = 10 * pm.bytesPerRow + 20 * 4
            let expectedAlpha: UInt8 = index == 0 ? 127 : 5
            #expect(pm.rgbaData[center + 3] == expectedAlpha)
            #expect(st.rgbaData[center + 3] == expectedAlpha)

            // Straight RGBA8 preserves exact un-premultiplied RGB (200, 100, 50) with zero 8-bit quantization drift.
            #expect(st.rgbaData[center] == 200)
            #expect(st.rgbaData[center + 1] == 100)
            #expect(st.rgbaData[center + 2] == 50)

            // Premultiplied RGBA8 scales RGB by alpha.
            let expectedPMR = UInt8((200.0 * Double(expectedAlpha) / 255.0).rounded())
            let expectedPMG = UInt8((100.0 * Double(expectedAlpha) / 255.0).rounded())
            let expectedPMB = UInt8((50.0 * Double(expectedAlpha) / 255.0).rounded())
            #expect(pm.rgbaData[center] == expectedPMR)
            #expect(pm.rgbaData[center + 1] == expectedPMG)
            #expect(pm.rgbaData[center + 2] == expectedPMB)
        }
    }

    @Test(arguments: [true, false])
    func blankTimestampsGapsAndTrailingClearScreenEmitEmptyData(cropToTightBounds: Bool) async throws {
        let script = Self.makeScript([
            Self.dialogue("First", start: "0:00:01.00", end: "0:00:02.00"),
            Self.dialogue("Second", start: "0:00:05.00", end: "0:00:06.00"),
        ])

        // Explicit blank timestamps (before first event, inside gap, after final event).
        let pointFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: script,
                canvasSize: Self.size,
                times: .seconds([0.5, 3.0, 7.0]),
                cropToTightBounds: cropToTightBounds,
                configuration: Self.enabled
            )
        )
        try #require(pointFrames.count == 3)
        for frame in pointFrames {
            #expect(frame.isEmpty)
            #expect(frame.rgbaData.isEmpty)
            #expect(frame.placementRect == .zero)
            #expect(frame.activeRegions.isEmpty)
            #expect(frame.width == 0)
            #expect(frame.height == 0)
            #expect(frame.bytesPerRow == 0)
        }

        // .distinctEventSpans: Event 1 [1, 2), Gap [2, 5), Event 2 [5, 6), Trailing clear [6, nil).
        let spanFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: script,
                canvasSize: Self.size,
                times: .distinctEventSpans,
                cropToTightBounds: cropToTightBounds,
                configuration: Self.enabled
            )
        )
        try #require(spanFrames.count == 4)

        #expect(!spanFrames[0].isEmpty)
        #expect(spanFrames[0].startTime == RationalTime(rawPTS: 1_000, timebase: Rational(1, 1_000)))
        #expect(spanFrames[0].endTime == RationalTime(rawPTS: 2_000, timebase: Rational(1, 1_000)))
        #expect(spanFrames[0].timestamp == 1.0)
        #expect(spanFrames[0].endTimestamp == 2.0)

        // Inter-event gap
        #expect(spanFrames[1].isEmpty)
        #expect(spanFrames[1].rgbaData.isEmpty)
        #expect(spanFrames[1].placementRect == .zero)
        #expect(spanFrames[1].activeRegions.isEmpty)
        #expect(spanFrames[1].startTime == RationalTime(rawPTS: 2_000, timebase: Rational(1, 1_000)))
        #expect(spanFrames[1].endTime == RationalTime(rawPTS: 5_000, timebase: Rational(1, 1_000)))

        #expect(!spanFrames[2].isEmpty)
        #expect(spanFrames[2].startTime == RationalTime(rawPTS: 5_000, timebase: Rational(1, 1_000)))
        #expect(spanFrames[2].endTime == RationalTime(rawPTS: 6_000, timebase: Rational(1, 1_000)))

        // Trailing clear-screen epoch
        #expect(spanFrames[3].isEmpty)
        #expect(spanFrames[3].rgbaData.isEmpty)
        #expect(spanFrames[3].placementRect == .zero)
        #expect(spanFrames[3].activeRegions.isEmpty)
        #expect(spanFrames[3].startTime == RationalTime(rawPTS: 6_000, timebase: Rational(1, 1_000)))
        #expect(spanFrames[3].endTime == nil)
        #expect(spanFrames[3].endTimestamp == nil)
    }

    @Test func distinctRenderedSpansOnExact23976GridWithFadeAndSilentGap() async throws {
        // Event 1: [1.0s, 2.0s) with 400ms fade-in (\fad(400, 0)), steady plateau after 1.4s.
        // Silent gap: [2.0s, 10.0s) (8 full seconds = ~192 video frames that must collapse into 1 empty span).
        // Event 2: [10.0s, 11.0s) static text (24 video frames that must collapse into 1 visible span).
        let script = Self.makeScript([
            Self.dialogue(
                #"{\fad(400,0)\an7\pos(40,40)\1c&HFFFFFF&\bord0\shad0\p1}m 0 0 l 40 0 40 20 0 20 0 0"#,
                start: "0:00:01.00",
                end: "0:00:02.00"
            ),
            Self.dialogue(
                #"{\an7\pos(40,40)\1c&H00FF00&\bord0\shad0\p1}m 0 0 l 40 0 40 20 0 20 0 0"#,
                start: "0:00:10.00",
                end: "0:00:11.00"
            ),
        ], outline: 0, shadow: 0)

        let fps = RationalTime(value: 24_000, timescale: 1_001)
        let frames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: script,
                canvasSize: Self.size,
                times: .distinctRenderedSpans(frameRate: fps),
                cropToTightBounds: true,
                pixelFormat: .premultipliedRGBA8,
                configuration: Self.enabled
            )
        )

        // Verify every startTime and endTime lies strictly on the exact 1001/24000 rational grid.
        for frame in frames {
            #expect(frame.startTime.timescale == 24_000)
            #expect(frame.startTime.value % 1_001 == 0)
            if let end = frame.endTime {
                #expect(end.timescale == 24_000)
                #expect(end.value % 1_001 == 0)
                #expect(end > frame.startTime)
            }
        }
        // Contiguous chain: each span's endTime equals the next span's startTime.
        for index in 0..<(frames.count - 1) {
            #expect(frames[index].endTime == frames[index + 1].startTime)
        }
        // Last frame is the trailing clear-screen epoch.
        let trailing = try #require(frames.last)
        #expect(trailing.isEmpty)
        #expect(trailing.endTime == nil)
        #expect(trailing.startTime == RationalTime(value: 264 * 1_001, timescale: 24_000))

        // Event 1 fade progression: multiple increasing-alpha frames during [1.0s, 1.4s), then steady plateau.
        let event1Visible = frames.filter { !$0.isEmpty && $0.timestamp < 2.0 }
        #expect(event1Visible.count >= 8)
        let alphas = event1Visible.map { frame -> UInt8 in
            let center = (frame.height / 2) * frame.bytesPerRow + (frame.width / 2) * 4
            return frame.rgbaData[center + 3]
        }
        #expect(alphas.first ?? 255 < alphas.last ?? 0)
        #expect(alphas.last == 255)
        // Steady plateau after fade-in coalesced into a span longer than 1 frame (~0.6s).
        let plateau = try #require(event1Visible.last)
        let plateauDuration = (plateau.endTimestamp ?? plateau.timestamp) - plateau.timestamp
        #expect(plateauDuration > 0.4)

        // Silent 8-second gap [2.002s, 10.010s) collapsed into exactly 1 empty span (no per-frame bloat).
        let gapSpans = frames.filter { $0.isEmpty && $0.endTime != nil && $0.timestamp >= 2.0 && $0.timestamp < 10.0 }
        try #require(gapSpans.count == 1)
        #expect(gapSpans[0].startTime == RationalTime(value: 48 * 1_001, timescale: 24_000))
        #expect(gapSpans[0].endTime == RationalTime(value: 240 * 1_001, timescale: 24_000))

        // Static Event 2 [10.010s, 11.011s) collapsed into exactly 1 visible span.
        let event2Visible = frames.filter { !$0.isEmpty && $0.timestamp >= 10.0 }
        try #require(event2Visible.count == 1)
        #expect(event2Visible[0].startTime == RationalTime(value: 240 * 1_001, timescale: 24_000))
        #expect(event2Visible[0].endTime == RationalTime(value: 264 * 1_001, timescale: 24_000))

        // ASSBatchInspector also handles .distinctEventSpans and .distinctRenderedSpans cleanly.
        let batchEventSpans = try await PsychoFrameTools.inspectASSBatch(
            ASSBatchInspectionRequest(
                script: script,
                canvasSize: Self.size,
                times: .distinctEventSpans,
                configuration: Self.enabled
            )
        )
        #expect(batchEventSpans.samples.count == 4)

        let batchRenderedSpans = try await PsychoFrameTools.inspectASSBatch(
            ASSBatchInspectionRequest(
                script: script,
                canvasSize: Self.size,
                times: .distinctRenderedSpans(frameRate: fps),
                configuration: Self.enabled
            )
        )
        #expect(batchRenderedSpans.samples.count >= 10)
        #expect(batchRenderedSpans.samples.allSatisfy { $0.time.timescale == 24_000 && $0.time.value % 1_001 == 0 })
    }

    @Test func privateFontAttachmentAndAllowSystemFontFallbackFalse() async throws {
        let uniqueFamily = "PsychoFramePrivateRasterFont041"
        let fontData = try Self.makeRenamedTrueTypeFont(familyName: uniqueFamily)

        // 1. Attached custom font renders cleanly with allowSystemFontFallback == false (headless, no NSWindow/decoder).
        let privateScript = Self.makeScript([Self.dialogue("Private Font OK")], font: uniqueFamily)
        let privateFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: privateScript,
                canvasSize: Self.size,
                fonts: [.data(name: "\(uniqueFamily).ttf", data: fontData)],
                times: .seconds([1.5]),
                allowSystemFontFallback: false,
                configuration: Self.enabled
            )
        )
        let privateFrame = try #require(privateFrames.first)
        #expect(!privateFrame.isEmpty)
        #expect(privateFrame.width > 10 && privateFrame.height > 10)

        // 2. System font ("Helvetica") with allowSystemFontFallback == false and fonts: [] produces NO glyphs.
        let systemOnlyScript = Self.makeScript([Self.dialogue("System Only")], font: "Helvetica")
        let blockedFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: systemOnlyScript,
                canvasSize: Self.size,
                fonts: [],
                times: .seconds([1.5]),
                allowSystemFontFallback: false,
                configuration: Self.enabled
            )
        )
        let blockedFrame = try #require(blockedFrames.first)
        #expect(blockedFrame.isEmpty)
        #expect(blockedFrame.rgbaData.isEmpty)
        #expect(blockedFrame.placementRect == .zero)
        #expect(blockedFrame.activeRegions.isEmpty)

        // 3. With allowSystemFontFallback == true (default), the exact same script renders glyphs via macOS CoreText.
        let fallbackFrames = try await Self.collect(
            ASSBitmapRasterizationRequest(
                script: systemOnlyScript,
                canvasSize: Self.size,
                fonts: [],
                times: .seconds([1.5]),
                allowSystemFontFallback: true,
                configuration: Self.enabled
            )
        )
        let fallbackFrame = try #require(fallbackFrames.first)
        #expect(!fallbackFrame.isEmpty)

        // 4. ASSBatchInspector with allowSystemFontFallback == false does not use system fonts
        //    and does not emit CoreText system-only diagnostics claiming Helvetica is available.
        let batchReport = try await PsychoFrameTools.inspectASSBatch(
            ASSBatchInspectionRequest(
                script: systemOnlyScript,
                canvasSize: Self.size,
                times: .seconds([1.5]),
                fonts: [],
                allowSystemFontFallback: false,
                configuration: Self.enabled
            )
        )
        let sample = try #require(batchReport.samples.first)
        let inspectedEvent = try #require(sample.events.first)
        #expect(inspectedEvent.visiblePixelCount == 0)
        #expect(inspectedEvent.composedBounds == nil)
        #expect(!batchReport.fontDiagnostics.contains { $0.confidence == .coreTextBasicMapping })
        #expect(!batchReport.fontDiagnostics.contains { $0.confidence == .complexShapingQualified })
    }

    @Test func cancellationBoundsAndValidationGuards() async throws {
        // 1. Disabled .assBatchInspection (nil config and .default config) throws immediately before file access.
        let missingFile = URL(filePath: "/nonexistent/psycho-frame-v041-missing.ass")
        for config in [nil, PsychoFrameConfiguration.default] {
            let disabledRequest = ASSBitmapRasterizationRequest(
                script: .file(missingFile),
                canvasSize: Self.size,
                times: .distinctEventSpans,
                configuration: config
            )
            await #expect(throws: ASSInspectionError.capabilityDisabled(.assBatchInspection)) {
                _ = try await Self.collect(disabledRequest)
            }
        }

        // 2. Oversized canvases above 3840x2160 throw PixelBufferError.invalidDimensions before file access.
        for badSize in [
            VideoSize(width: 3_841, height: 2_160),
            VideoSize(width: 3_840, height: 2_161),
            VideoSize(width: 7_680, height: 4_320),
            VideoSize(width: 0, height: 1_080),
        ] {
            let oversized = ASSBitmapRasterizationRequest(
                script: .file(missingFile),
                canvasSize: badSize,
                times: .distinctEventSpans,
                configuration: Self.enabled
            )
            await #expect(throws: PixelBufferError.invalidDimensions) {
                _ = try await Self.collect(oversized)
            }
        }

        // 3. Invalid frameRate throws TimelineError.invalidArgument.
        let minimalScript = Self.makeScript([Self.dialogue("Check")])
        for badRate in [
            RationalTime(value: 0, timescale: 1_001),
            RationalTime(value: -24_000, timescale: 1_001),
            RationalTime(value: 24_000, timescale: 0),
            RationalTime(value: 24_000, timescale: -1),
        ] {
            let invalidRateReq = ASSBitmapRasterizationRequest(
                script: minimalScript,
                canvasSize: Self.size,
                times: .distinctRenderedSpans(frameRate: badRate),
                configuration: Self.enabled
            )
            await #expect(throws: TimelineError.invalidArgument) {
                _ = try await Self.collect(invalidRateReq)
            }
        }

        // 4. Cooperative cancellation mid-stream aborts cleanly in < 250 ms.
        let busyLines = Array(repeating: Self.dialogue("Active cancellation check", start: "0:00:01.00", end: "0:00:05.00"), count: 400)
        let cancelRequest = ASSBitmapRasterizationRequest(
            script: Self.makeScript(busyLines),
            canvasSize: Self.size,
            times: .seconds([0, 0.1, 0.2] + Array(repeating: 1.5, count: 500)),
            configuration: Self.enabled
        )
        let stream = PsychoFrameTools.rasterizeASSBitmaps(cancelRequest)
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let job = Task {
            defer { signal.finish() }
            var seen = 0
            for try await _ in stream {
                seen += 1
                if seen == 3 { signal.yield(()) }
            }
        }
        for await _ in ready { break }
        try await Task.sleep(for: .milliseconds(2))
        let started = ContinuousClock.now
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(started.duration(to: .now) < .milliseconds(250))
    }

    /// Clones `/System/Library/Fonts/Monaco.ttf` in memory and rewrites its OpenType `name` table
    /// to a unique family name so `libass` can only resolve it from attached font bytes.
    private static func makeRenamedTrueTypeFont(familyName: String) throws -> Data {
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
        let nameTag: UInt32 = 0x6E61_6D65
        let headTag: UInt32 = 0x6865_6164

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
            output.append(be32(table.tag))
            output.append(be32(tableChecksum(table.data)))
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
}
