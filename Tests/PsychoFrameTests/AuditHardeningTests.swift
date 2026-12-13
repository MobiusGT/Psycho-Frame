import CoreGraphics
import CoreMedia
import Foundation
@testable import PsychoFrame
import ReelCore
import ReelEngine
import Synchronization
import Testing

@Suite(.serialized) struct AuditHardeningTests {
    // MARK: - 1. Repeated Lifecycle Stress & Controller Deallocation

    @Test @MainActor func repeatedLifecycleStressDeallocatesControllerCleanly() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        let url = try await fixtures.make("stress.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=25:duration=1.2",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=1.2",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-g", "10", "-bf", "0", "-pix_fmt", "yuv420p",
            "-c:a", "flac",
        ])

        let scriptPrimary = Self.simpleASS(text: "Cycle primary", playRes: (160, 96))
        let scriptSecondary = Self.simpleASS(text: "Cycle secondary", playRes: (160, 96))
        let started = ContinuousClock.now

        for cycle in 0..<14 {
            weak var weakController: PsychoFrameController?
            do {
                let controller = PsychoFrameController(configuration: .init(
                    enabledCapabilities: [
                        .packetIndex,
                        .gopRingBuffer,
                        .frameTap,
                        .pipelineTelemetry,
                        .frameTelemetry,
                        .liveASSOverride,
                        .subtitleBoundingRects,
                        .offClockFrameCapture,
                        .boundedRangePlayback,
                    ],
                    decoderPolicy: cycle.isMultiple(of: 2) ? .forceSoftwareRaw : .automatic,
                    audioOutputEnabled: false
                ))
                weakController = controller

                _ = try await controller.load(.file(url))
                #expect(controller.mediaInfo?.videoStreamIndex != nil)
                let index = try #require(await controller.waitForPacketIndex())
                #expect(index.count >= 25)

                await controller.play()
                try await Task.sleep(for: .milliseconds(25))
                await controller.pause()
                #expect(controller.playbackState == .paused)

                let seekMs = Double((cycle % 5) * 160 + 80)
                try await controller.seek(CMTime(seconds: seekMs / 1_000.0, preferredTimescale: 1_000))
                let fwd = try await controller.stepFrame(by: 1)
                let back = try await controller.stepFrame(by: -1)
                #expect(fwd != nil)
                #expect(back != nil)

                try await controller.setLiveASSOverride(scriptPrimary, slot: .primary)
                try await controller.setLiveASSOverride(scriptSecondary, slot: .secondary)
                await controller.setActiveLiveASSSlot(.secondary)
                #expect(!controller.renderedSubtitleRects.isEmpty)

                if cycle.isMultiple(of: 4) {
                    let captured = try await controller.captureFrame(atMs: 200, includeSubtitles: true)
                    #expect(captured.width == 160 && captured.height == 96)
                }

                await controller.teardown()
                #expect(controller.playbackState == .idle)
                #expect(controller.mediaInfo == nil)
                #expect(controller.gopRingBufferStats == nil)
                #expect(controller.subtitleEngine == nil)
                #expect(controller.renderedSubtitleRects.isEmpty)
            }

            // Allow any detached teardown continuation to settle, then confirm zero retain cycles.
            let settled = await Self.waitUntil(timeout: .seconds(2)) { weakController == nil }
            #expect(settled, "PsychoFrameController leaked on lifecycle cycle \(cycle)")
        }

        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .seconds(45), "14 full lifecycle cycles took unexpectedly long: \(elapsed)")
    }

    // MARK: - 2. Malformed, Truncated, Zero-Byte & Nonexistent Media Resilience

    @Test func malformedTruncatedZeroByteAndNonexistentInputsReturnTypedErrors() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        let (badFiles, badDVDs) = try await Self.prepareMalformedFixtures(in: fixtures)

        let controller = await MainActor.run {
            PsychoFrameController(configuration: .init(
                enabledCapabilities: [.packetIndex, .gopRingBuffer, .frameTap, .pipelineTelemetry],
                audioOutputEnabled: false
            ))
        }
        for badURL in badFiles {
            let source = MediaSource.file(badURL)

            await #expect(throws: (any Error).self, "probe should reject \(badURL.lastPathComponent)") {
                _ = try await PsychoFrameTools.probe(source)
            }
            await #expect(throws: (any Error).self, "indexVideoPackets should reject \(badURL.lastPathComponent)") {
                _ = try await PsychoFrameTools.indexVideoPackets(source)
            }
            await #expect(throws: (any Error).self, "extractWaveformPeaks should reject \(badURL.lastPathComponent)") {
                _ = try await PsychoFrameTools.extractWaveformPeaks(from: source, bucketCount: 16)
            }
            await #expect(throws: (any Error).self, "captureFrame should reject \(badURL.lastPathComponent)") {
                _ = try await PsychoFrameTools.captureFrame(from: source, at: .init(milliseconds: 0))
            }
            await #expect(throws: (any Error).self, "generateThumbnailStrip should reject \(badURL.lastPathComponent)") {
                for try await _ in PsychoFrameTools.generateThumbnailStrip(from: source, count: 2, maxDimension: 64) {}
            }
            let clipOut = fixtures.directory.appending(path: "clip-\(UUID().uuidString).mkv")
            await #expect(throws: (any Error).self, "exportLosslessClip should reject \(badURL.lastPathComponent)") {
                try await PsychoFrameTools.exportLosslessClip(
                    from: source,
                    range: .init(startMs: 0, endMs: 200),
                    to: clipOut
                )
            }
            #expect(!FileManager.default.fileExists(atPath: clipOut.path(percentEncoded: false)))

            await #expect(throws: (any Error).self, "controller.open should reject \(badURL.lastPathComponent)") {
                _ = try await controller.open(source)
            }
            let (state, info) = await MainActor.run { (controller.playbackState, controller.mediaInfo) }
            #expect(state == .failed)
            #expect(info == nil)
        }
        await controller.teardown()
        #expect(await MainActor.run { controller.playbackState } == .idle)

        for badDVD in badDVDs {
            do {
                _ = try await PsychoFrameTools.catalogDVD(at: badDVD)
                Issue.record("catalogDVD unexpectedly succeeded on \(badDVD.lastPathComponent)")
            } catch let error as PsychoFrameError {
                switch error {
                case .invalidDVDFolder, .dvdReadFailed, .dvdUnsupportedInBuildFlavor:
                    break
                default:
                    Issue.record("Unexpected PsychoFrameError for \(badDVD.lastPathComponent): \(error)")
                }
            } catch {
                Issue.record("Expected typed PsychoFrameError for \(badDVD.lastPathComponent), got \(error)")
            }

            let exportDest = fixtures.directory.appending(path: "dvd-\(UUID().uuidString).mkv")
            await #expect(throws: PsychoFrameError.self) {
                try await PsychoFrameTools.exportDVDTitleLossless(from: badDVD, titleIndex: 1, to: exportDest)
            }
            #expect(!FileManager.default.fileExists(atPath: exportDest.path(percentEncoded: false)))
        }
    }

    @concurrent
    private static func prepareMalformedFixtures(in fixtures: Fixtures) async throws -> (files: [URL], dvds: [URL]) {
        let validMKV = try await fixtures.make("good.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.4",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
        ])
        let validMP4 = try await fixtures.make("good.mp4", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.4",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
        ])

        let zeroMKV = fixtures.directory.appending(path: "zero.mkv")
        let zeroMP4 = fixtures.directory.appending(path: "zero.mp4")
        let garbageMKV = fixtures.directory.appending(path: "garbage.mkv")
        let garbageMP4 = fixtures.directory.appending(path: "garbage.mp4")
        let garbageVOB = fixtures.directory.appending(path: "garbage.vob")
        let truncatedMKV = fixtures.directory.appending(path: "truncated.mkv")
        let truncatedMP4 = fixtures.directory.appending(path: "truncated.mp4")
        let missingFile = fixtures.directory.appending(path: "does-not-exist.mkv")

        try Data().write(to: zeroMKV)
        try Data().write(to: zeroMP4)
        let garbage = Data((0..<2_048).map { UInt8(($0 * 73 + 19) & 0xFF) })
        try garbage.write(to: garbageMKV)
        try garbage.write(to: garbageMP4)
        try garbage.write(to: garbageVOB)
        try Data(contentsOf: validMKV).prefix(256).write(to: truncatedMKV)
        try Data(contentsOf: validMP4).prefix(256).write(to: truncatedMP4)

        let missingDVD = fixtures.directory.appending(path: "NO_SUCH_DISC", directoryHint: .isDirectory)
        let emptyDVD = fixtures.directory.appending(path: "EMPTY_DISC", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: emptyDVD, withIntermediateDirectories: true)
        let corruptDVD = fixtures.directory.appending(path: "CORRUPT_DISC/VIDEO_TS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: corruptDVD, withIntermediateDirectories: true)
        try garbage.write(to: corruptDVD.appending(path: "VIDEO_TS.IFO"))
        try garbage.write(to: corruptDVD.appending(path: "VTS_01_0.IFO"))
        try garbage.write(to: corruptDVD.appending(path: "VTS_01_1.VOB"))

        return (
            [zeroMKV, zeroMP4, garbageMKV, garbageMP4, garbageVOB, truncatedMKV, truncatedMP4, missingFile],
            [missingDVD, emptyDVD, corruptDVD]
        )
    }

    // MARK: - 3. Audio-Only, Video-Only & RGB Pixel-Format Edge Cases

    @Test func audioOnlyVideoOnlyAndRGBStreamsHandleBoundariesCleanly() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        let audioOnly = try await fixtures.make("audio_only.mka", [
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=0.6",
            "-c:a", "flac",
        ])
        let videoOnly = try await fixtures.make("video_only.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.6",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
        ])
        let rgbVideo = try await fixtures.make("rgb.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.4",
            "-c:v", "ffv1", "-pix_fmt", "bgr0",
        ])

        // Audio-only: probe & waveform peaks succeed; video-only tools return typed errors.
        let audioProbe = try await PsychoFrameTools.probe(.file(audioOnly))
        #expect(audioProbe.codedSize == nil)
        #expect(audioProbe.audioTracks.count == 1)

        let peaks = try await PsychoFrameTools.extractWaveformPeaks(from: .file(audioOnly), bucketCount: 16)
        #expect(peaks.buckets.count == 16)
        #expect(peaks.buckets.contains { $0.rms > 0 })

        await #expect(throws: EngineError.noPlayableStream) {
            _ = try await PsychoFrameTools.indexVideoPackets(.file(audioOnly))
        }
        await #expect(throws: EngineError.noPlayableStream) {
            _ = try await PsychoFrameTools.captureFrame(from: .file(audioOnly), at: .init(milliseconds: 0))
        }
        await #expect(throws: EngineError.noPlayableStream) {
            for try await _ in PsychoFrameTools.generateThumbnailStrip(from: .file(audioOnly), count: 2, maxDimension: 64) {}
        }

        let audioController = await MainActor.run {
            PsychoFrameController(configuration: .init(
                enabledCapabilities: [.packetIndex, .gopRingBuffer, .frameTap],
                audioOutputEnabled: false
            ))
        }
        let audioInfo = try await audioController.open(.file(audioOnly))
        #expect(audioInfo.videoStreamIndex == nil)
        #expect(await MainActor.run { audioController.packetIndex } == nil)
        await #expect(throws: EngineError.noPlayableStream) {
            _ = try await audioController.stepFrame(by: 1)
        }
        await audioController.teardown()

        // Video-only: waveform peaks rejects cleanly with TimelineError.invalidTrack.
        await #expect(throws: TimelineError.invalidTrack) {
            _ = try await PsychoFrameTools.extractWaveformPeaks(from: .file(videoOnly), bucketCount: 8)
        }

        // RGB-coded video: off-clock captureFrame and thumbnail strip succeed without swscale matrix error.
        let rgbImage = try await PsychoFrameTools.captureFrame(from: .file(rgbVideo), at: .init(milliseconds: 80))
        #expect(rgbImage.width == 96 && rgbImage.height == 64)
        var rgbThumbs = 0
        for try await thumb in PsychoFrameTools.generateThumbnailStrip(from: .file(rgbVideo), count: 2, maxDimension: 64) {
            #expect(thumb.image.width > 0 && thumb.image.height > 0)
            rgbThumbs += 1
        }
        #expect(rgbThumbs == 2)
    }

    // MARK: - 4. Overlapping Rapid Transport / Load / Teardown Cancellation Safety

    @Test @MainActor func overlappingLoadSeekPlayRangeAndTeardownAreCancellationSafe() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        let fileA = try await fixtures.make("overlapA.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=25:duration=1.5",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=1.5",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-g", "10", "-bf", "0", "-pix_fmt", "yuv420p",
            "-c:a", "flac",
        ])
        let fileB = try await fixtures.make("overlapB.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=25:duration=1.5",
            "-f", "lavfi", "-i", "sine=f=660:r=48000:d=1.5",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-g", "10", "-bf", "0", "-pix_fmt", "yuv420p",
            "-c:a", "flac",
        ])

        let rangeCompletedAfterTeardown = Atomic<Int>(0)
        let metadataAfterTeardown = Atomic<Int>(0)
        let tornDown = Atomic<Bool>(false)

        weak var weakController: PsychoFrameController?
        do {
            let controller = PsychoFrameController(configuration: .init(
                enabledCapabilities: [
                    .packetIndex,
                    .gopRingBuffer,
                    .frameTap,
                    .pipelineTelemetry,
                    .frameTelemetry,
                    .boundedRangePlayback,
                    .sourceSwap,
                    .offClockFrameCapture,
                    .audioPeakTap,
                    .backgroundKeyframeThumbnailStrip,
                    .liveASSOverride,
                    .subtitleBoundingRects,
                ],
                audioOutputEnabled: false
            ))
            weakController = controller

            controller.setFrameMetadataHandler { _ in
                if tornDown.load(ordering: .acquiring) {
                    metadataAfterTeardown.add(1, ordering: .relaxed)
                }
            }

            // Fire overlapping loads so the first is cancelled in flight by the second.
            let load1 = Task { try await controller.load(.file(fileA)) }
            let load2 = Task { try await controller.load(.file(fileB)) }
            _ = try? await load1.value
            _ = try await load2.value
            #expect(controller.activeSource == .file(fileB))

            // Fire rapid overlapping seeks, steps, range playback, subtitle updates, and off-clock work.
            let rangeTask = Task {
                try? await controller.playRange(.init(startMs: 100, endMs: 900), loop: true) {
                    if tornDown.load(ordering: .acquiring) {
                        rangeCompletedAfterTeardown.add(1, ordering: .relaxed)
                    }
                }
            }
            let seekTask1 = Task { try? await controller.seek(CMTime(seconds: 0.4, preferredTimescale: 1_000)) }
            let seekTask2 = Task { try? await controller.seek(CMTime(seconds: 0.8, preferredTimescale: 1_000)) }
            let stepTask = Task { _ = try? await controller.stepFrame(by: 2) }
            let subTask = Task {
                try? await controller.setLiveASSOverride(Self.simpleASS(text: "Overlap", playRes: (160, 96)), slot: .primary)
            }
            let captureTask = Task { _ = try? await controller.captureFrame(atMs: 300, includeSubtitles: true) }
            let thumbTask = Task {
                if let stream = try? controller.generateThumbnailStrip(count: 4, maxDimension: 64) {
                    for try await _ in stream {}
                }
            }
            let peakTask = Task { _ = try? await PsychoFrameTools.extractWaveformPeaks(from: .file(fileB), bucketCount: 32) }

            // Mutate color/display policy mid-flight to exercise syncDisplayOverrides cancellation.
            controller.colorOverride = .init(matrix: .bt709, range: .full)
            controller.viewportDisplayPolicy = .init(cropMode: .rawCoded, aspectMode: .storagePAR, scalingFilter: .nearest)

            try await Task.sleep(for: .milliseconds(30))
            await controller.teardown()
            tornDown.store(true, ordering: .releasing)

            // Wait for every background/concurrent task to wind down cleanly.
            _ = await rangeTask.result
            _ = await seekTask1.result
            _ = await seekTask2.result
            _ = await stepTask.result
            _ = await subTask.result
            _ = await captureTask.result
            _ = await thumbTask.result
            _ = await peakTask.result

            // Give any stray callbacks a window to surface if a leak existed.
            try await Task.sleep(for: .milliseconds(80))

            #expect(controller.playbackState == .idle)
            #expect(controller.activeRange == nil)
            #expect(controller.opening == nil)
            #expect(controller.ringBuffer == nil)
            #expect(controller.subtitlePlaybackTask == nil)
            #expect(controller.displayOverrideSyncTask == nil)
            #expect(controller.peakTask == nil)
            #expect(controller.syncTask == nil)
            #expect(rangeCompletedAfterTeardown.load(ordering: .relaxed) == 0)
            #expect(metadataAfterTeardown.load(ordering: .relaxed) == 0)
        }

        let deallocated = await Self.waitUntil(timeout: .seconds(2)) { weakController == nil }
        #expect(deallocated, "Controller retained after overlapping operations + teardown")
    }

    // MARK: - 5. Pre-Cancelled & Mid-Flight Cancelled Async Tool Operations

    @Test func cancelledAsyncToolsAbortCleanlyWithoutLeaks() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }

        let url = try await fixtures.make("cancel.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=128x72:rate=25:duration=1.0",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=1.0",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
            "-c:a", "flac",
        ])
        let source = MediaSource.file(url)
        let clipDest = fixtures.directory.appending(path: "cancelled-clip.mkv")
        let dvdDest = fixtures.directory.appending(path: "cancelled-dvd.mkv")

        func expectPreCancelled(_ work: @escaping @Sendable () async throws -> Void) async {
            let task = Task {
                try await Task.sleep(for: .seconds(5))
                try await work()
            }
            task.cancel()
            _ = await task.result

            let immediate = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await work()
            }
            do {
                try await immediate.value
                Issue.record("Expected CancellationError for pre-cancelled operation")
            } catch is CancellationError {
                // Expected.
            } catch {
                Issue.record("Expected CancellationError, got \(error)")
            }
        }

        await expectPreCancelled { _ = try await PsychoFrameTools.probe(source) }
        await expectPreCancelled { _ = try await PsychoFrameTools.indexVideoPackets(source) }
        await expectPreCancelled { _ = try await PsychoFrameTools.extractWaveformPeaks(from: source, bucketCount: 16) }
        await expectPreCancelled { _ = try await PsychoFrameTools.captureFrame(from: source, at: .init(milliseconds: 100)) }
        await expectPreCancelled {
            try await PsychoFrameTools.exportLosslessClip(from: source, range: .init(startMs: 0, endMs: 500), to: clipDest)
        }
        await expectPreCancelled { _ = try await PsychoFrameTools.catalogDVD(at: fixtures.directory) }
        await expectPreCancelled {
            try await PsychoFrameTools.exportDVDTitleLossless(from: fixtures.directory, titleIndex: 1, to: dvdDest)
        }
        // Pre-cancelled AsyncThrowingStream exits immediately with 0 items or CancellationError.
        let cancelledStrip = Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            var yielded = 0
            do {
                for try await _ in PsychoFrameTools.generateThumbnailStrip(from: source, count: 4, maxDimension: 64) {
                    yielded += 1
                }
            } catch is CancellationError {
                // Also valid if unfolding ran and caught cancellation.
            }
            return yielded
        }
        #expect(try await cancelledStrip.value == 0)

        #expect(!FileManager.default.fileExists(atPath: clipDest.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: dvdDest.path(percentEncoded: false)))

        // Mid-flight cancellation of thumbnail strip after receiving first frame.
        let stripTask = Task { () throws -> Int in
            var received = 0
            for try await thumb in PsychoFrameTools.generateThumbnailStrip(from: source, count: 10, maxDimension: 64) {
                received += 1
                #expect(thumb.image.width > 0)
                if received == 1 { break }
            }
            return received
        }
        #expect(try await stripTask.value == 1)
    }

    // MARK: - 6. Concurrent Subtitle Engine Creation & Atomic Font Validation

    @Test @MainActor func concurrentSubtitleEngineCreationAndFontValidationAreAtomic() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("sub_atomic.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=25:duration=0.6",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
        ])

        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride, .subtitleBoundingRects],
            audioOutputEnabled: false
        ))
        _ = try await controller.open(.file(url))
        #expect(controller.subtitleEngine == nil)

        // Concurrent installation on both slots from a cold controller must share one engine instance.
        let primaryScript = Self.simpleASS(text: "{\\an8\\pos(80,16)}TOP", playRes: (160, 96))
        let secondaryScript = Self.simpleASS(text: "{\\an2\\pos(80,84)}BOTTOM", playRes: (160, 96))
        async let installPrimary: Void = controller.setLiveASSOverride(primaryScript, slot: .primary)
        async let installSecondary: Void = controller.setLiveASSOverride(secondaryScript, slot: .secondary)
        _ = try await (installPrimary, installSecondary)

        await controller.setActiveLiveASSSlot(.primary)
        let primaryRect = try #require(controller.renderedSubtitleRects.first)
        await controller.setActiveLiveASSSlot(.secondary)
        let secondaryRect = try #require(controller.renderedSubtitleRects.first)
        #expect(primaryRect.normalizedRect.midY < secondaryRect.normalizedRect.midY)

        // Batch registerFonts containing an empty entry must fail atomically without mutating state.
        await #expect(throws: SubtitleError.emptyFontData("empty.ttf")) {
            try await controller.registerFonts([
                .data(name: "valid.ttf", data: Data([0, 1, 2, 3, 4])),
                .data(name: "empty.ttf", data: Data()),
            ])
        }
        let diagnostics = try #require(await controller.subtitleDiagnostics())
        #expect(diagnostics.registeredFontCount == 0)

        await controller.teardown()
    }

    // MARK: - 7. Default Configuration Zero Opt-In Cost

    @Test @MainActor func defaultConfigurationIncursZeroOptInOverhead() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("zero_cost.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=128x72:rate=25:duration=0.6",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=0.6",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "libx264", "-g", "10", "-pix_fmt", "yuv420p",
            "-c:a", "flac",
        ])

        let controller = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        #expect(controller.configuration.enabledCapabilities.isEmpty)
        #expect(!controller.configuration.integratesWithSystemMediaControls)
        #expect(!controller.configuration.allowsPictureInPicture)
        #expect(controller.configuration.deinterlaceMode == .off)

        _ = try await controller.open(.file(url))
        #expect(controller.packetIndex == nil)
        #expect(controller.ringBuffer == nil)
        #expect(controller.observation == nil)
        #expect(controller.diagnostics == nil)
        #expect(controller.activePipelineInfo == nil)
        #expect(controller.latestFrameMetadata == nil)
        #expect(controller.subtitleEngine == nil)
        #expect(controller.peakTask == nil)
        #expect(controller.audioPeaks == nil)
        #expect(controller.syncTask == nil)
        #expect(controller.burstPlayer == nil)
        #expect(await controller.currentFrameSnapshot() == nil)
        #expect(await controller.bufferedFrames(radius: 2).isEmpty)

        await controller.play()
        try await Task.sleep(for: .milliseconds(30))
        await controller.pause()
        let stepped = try await controller.stepFrame(by: 1)
        #expect(stepped == nil)
        #expect(controller.ringBuffer == nil)
        #expect(controller.subtitleEngine == nil)
        await controller.teardown()
    }

    // MARK: - Frame window, subtitle and DVD export regressions

    @Test @MainActor func unindexedSteppingReachesLastFrameDespiteReadAhead() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("read-ahead.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=0.4",
            "-c:v", "libx264", "-bf", "0", "-g", "10"
        ])
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.gopRingBuffer], decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false, gopRingBufferMaxFrames: 5
        ))
        try await player.open(.file(url))
        var stamps: [Int64] = []
        for _ in 0..<10 {
            let frame = try #require(try await player.stepFrame(by: 1))
            stamps.append(frame.pts.rawPTS)
        }
        #expect(stamps == [40, 80, 120, 160, 200, 240, 280, 320, 360, 360])
        await player.close()
    }

    @Test @MainActor func oversizedFilmstripStaysCenteredWithinFrameCap() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.make("filmstrip.mkv", [
            "-f", "lavfi", "-i", "testsrc2=size=96x64:rate=25:duration=1",
            "-c:v", "libx264", "-bf", "0", "-g", "10"
        ])
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.gopRingBuffer, .packetIndex], decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false, gopRingBufferMaxFrames: 5
        ))
        try await player.open(.file(url))
        let index = try #require(await player.waitForPacketIndex())
        let anchor = index.rationalTime(for: index.entries[12])
        let strip = await player.bufferedFrames(around: anchor, radius: .max)
        #expect(strip.map(\.pts.rawPTS) == index.entries[10...14].map(\.pts))
        let next = index.rationalTime(for: index.entries[13])
        let shifted = await player.bufferedFrames(around: next, radius: 20)
        #expect(shifted.map(\.pts.rawPTS) == index.entries[11...15].map(\.pts))
        _ = try await player.stepFrame(by: 1)
        let last = try #require(try await player.stepFrame(by: .max))
        #expect(last.pts.rawPTS == index.entries.last?.pts)
        #expect(PsychoFrameConfiguration(gopRingBufferMaxFrames: .max).gopRingBufferMaxFrames <= Int.max - 12)
        await player.close()
    }

    @Test @MainActor func viewportRefreshDoesNotCancelEmbeddedSelection() async throws {
        let fixtures = try Fixtures()
        defer { withExtendedLifetime(fixtures) {} }
        let url = try await fixtures.tracks()
        let controller = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.liveASSOverride], audioOutputEnabled: false
        ))
        try await controller.open(.file(url))
        _ = try await controller.ensureSubtitleEngine()
        let selection = Task.immediate { try await controller.selectSubtitleTrack(3) }
        controller.updateViewportContainerSize(CGSize(width: 640, height: 360))
        try await selection.value
        #expect(controller.selectedSubtitleTrackID == 3)
        #expect(await controller.currentSubtitleBitmap() != nil)
        await controller.teardown()
    }

    @Test func cachedSubtitleReflectsCurrentDynamicRange() async throws {
        let engine = try PsychoFrameSubtitleEngine()
        try await engine.setLiveASSOverride(Self.simpleASS(text: "Visible", playRes: (320, 180)), slot: .primary)
        let geometry = SubtitleRenderGeometry.exactFrame(width: 320, height: 180)
        let sdr = await engine.renderFrame(atMs: 100, geometry: geometry, isVideoHDR: false, includeBoundingRects: false)
        let hdr = await engine.renderFrame(atMs: 100, geometry: geometry, isVideoHDR: true, includeBoundingRects: false)
        #expect(!sdr.dynamicRangePolicy.isVideoHDR)
        #expect(hdr.dynamicRangePolicy.isVideoHDR)
    }

    @Test func failedReloadPreservesLiveTrackAndBounds() async throws {
        let engine = try PsychoFrameSubtitleEngine()
        try await engine.setLiveASSOverride(Self.simpleASS(text: "Visible", playRes: (320, 180)), slot: .primary)
        let geometry = SubtitleRenderGeometry.exactFrame(width: 320, height: 180)
        let before = await engine.renderFrame(atMs: 100, geometry: geometry, isVideoHDR: false, includeBoundingRects: true)
        try #require(!before.rects.isEmpty)
        await #expect(throws: SubtitleError.self) {
            try await engine.setLiveASSOverride("invalid script", slot: .primary)
        }
        let after = await engine.renderFrame(atMs: 200, geometry: geometry, isVideoHDR: false, includeBoundingRects: true)
        #expect(after.bitmap?.rect == before.bitmap?.rect)
        #expect(after.rects == before.rects)
        #expect(await engine.diagnostics().liveParseCount == 1)
    }

    @Test func exportRejectsIncompleteDVDChapterIndex() async throws {
        let fixture = try await SyntheticDVDFixture()
        // Route chapter 2 to PGC 2, program 1. FFmpeg stops when it leaves the initial PGC.
        let ifo = fixture.videoTSURL.appending(path: "VTS_01_0.IFO")
        var data = try Data(contentsOf: ifo)
        let secondChapter = 2_048 + 8 + 2 * 4 + 4
        try #require(Array(data[secondChapter..<(secondChapter + 4)]) == [0, 1, 0, 2])
        data.replaceSubrange(secondChapter..<(secondChapter + 4), with: [0, 2, 0, 1])
        // The first PGC follows the two search pointers and now contains one program.
        let programCount = 2 * 2_048 + 8 + 2 * 8 + 2
        try #require(data[programCount] == 2)
        data[programCount] = 1
        try data.write(to: ifo)
        let destination = fixture.rootDirectory.appending(path: "partial.mkv")
        await #expect(throws: PsychoFrameError.self) {
            try await PsychoFrameTools.exportDVDTitleLossless(from: fixture.discRootURL, titleIndex: 1, to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)))
    }

    // MARK: - Helpers

    @MainActor
    private static func waitUntil(timeout: Duration, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private static func simpleASS(text: String, playRes: (Int, Int)) -> String {
        """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: \(playRes.0)
        PlayResY: \(playRes.1)

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica Neue,24,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,1,0,2,8,8,8,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,,\(text)

        """
    }
}
