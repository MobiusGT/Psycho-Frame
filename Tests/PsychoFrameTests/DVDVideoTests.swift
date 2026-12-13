import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@testable import PsychoFrame
import ReelCore
import ReelEngine
import Synchronization
import Testing

@Suite(.serialized) struct DVDVideoTests {
    // MARK: - 1. Folder Resolution & libdvdread Title Cataloging

    @Test func catalogResolvesAllThreeFolderLayoutsAndAnimeMetadata() async throws {
        let fixture = try await SyntheticDVDFixture()
        let flatURL = try fixture.makeFlatLayoutCopy()

        // Layout 1: Disc root containing VIDEO_TS/
        let fromRoot = try await PsychoFrameTools.catalogDVD(at: fixture.discRootURL)
        #expect(fromRoot.rootURL == fixture.discRootURL.standardizedFileURL)
        #expect(fromRoot.videoTSURL == fixture.videoTSURL.standardizedFileURL)

        // Layout 2: VIDEO_TS/ directory itself
        let fromVideoTS = try await PsychoFrameTools.catalogDVD(at: fixture.videoTSURL)
        #expect(fromVideoTS.rootURL == fixture.discRootURL.standardizedFileURL)
        #expect(fromVideoTS.videoTSURL == fixture.videoTSURL.standardizedFileURL)

        // Layout 3: Flat folder containing VIDEO_TS.IFO + VTS_*.VOB directly
        let fromFlat = try await PsychoFrameTools.catalogDVD(at: flatURL)
        #expect(fromFlat.rootURL == flatURL.standardizedFileURL)
        #expect(fromFlat.videoTSURL == flatURL.standardizedFileURL)

        // All three layouts yield identical parsed title metadata and disc ID.
        #expect(fromRoot.titles == fromVideoTS.titles)
        #expect(fromRoot.titles == fromFlat.titles)
        #expect(fromRoot.discID != nil)
        #expect(fromRoot.discID?.count == 32)
        #expect(fromRoot.titles.count == 4)

        // Title 1: NTSC 720x480 4:3, 29.97 fps, 2 chapters, 2 AC-3 audio tracks (ja, en), 1 VobSub (en).
        let t1 = fromRoot.titles[0]
        #expect(t1.titleIndex == 1)
        #expect(t1.titleSetNumber == 1)
        #expect(t1.vtsTitleNumber == 1)
        #expect(t1.pgcNumber == 1)
        #expect(t1.videoStandard == .ntsc)
        #expect(t1.frameRate == Rational(30_000, 1_001))
        #expect(t1.codedSize == CGSize(width: 720, height: 480))
        #expect(t1.aspectRatio == Rational(4, 3))
        #expect(t1.angleCount == 1)
        #expect(!t1.isStub)
        #expect(!t1.isCSSEncrypted)
        #expect(t1.duration.cmTime.seconds >= 2.5)
        #expect(t1.chapters.count == 2)
        #expect(t1.chapters.map(\.index) == [1, 2])
        #expect(t1.chapters[0].startTime.rawPTS == 0)
        #expect(t1.chapters[0].duration.rawPTS >= 90_000)
        #expect(t1.chapters[1].startTime.rawPTS == t1.chapters[0].duration.rawPTS)
        #expect(t1.chapters[1].duration.rawPTS >= 90_000)
        #expect(t1.audioTracks.count == 2)
        #expect(t1.audioTracks.map(\.languageCode) == ["ja", "en"])
        #expect(t1.audioTracks.allSatisfy { $0.codec == "ac3" && $0.channelCount == 2 && $0.sampleRate == 48_000 })
        #expect(t1.subtitleTracks.count == 1)
        #expect(t1.subtitleTracks[0].languageCode == "en")
        #expect(t1.subtitleTracks[0].codec == "dvd_subtitle")
        #expect(!t1.subtitleTracks[0].isForced)

        // Title 2: Multi-PGC episodic title sharing VTS 1, 1 chapter, filtered to ja audio only.
        let t2 = fromRoot.titles[1]
        #expect(t2.titleIndex == 2)
        #expect(t2.titleSetNumber == 1)
        #expect(t2.pgcNumber == 2)
        #expect(!t2.isStub)
        #expect(t2.chapters.count == 1)
        #expect(t2.audioTracks.count == 1)
        #expect(t2.audioTracks[0].languageCode == "ja")

        // Title 3: PAL 720x576 16:9, 25 fps, 2 chapters, forced en VobSub.
        let t3 = fromRoot.titles[2]
        #expect(t3.titleIndex == 3)
        #expect(t3.titleSetNumber == 2)
        #expect(t3.videoStandard == .pal)
        #expect(t3.frameRate == Rational(25, 1))
        #expect(t3.codedSize == CGSize(width: 720, height: 576))
        #expect(t3.aspectRatio == Rational(16, 9))
        #expect(!t3.isStub)
        #expect(t3.chapters.count == 2)
        #expect(t3.audioTracks.map(\.languageCode) == ["ja"])
        #expect(t3.subtitleTracks.count == 1)
        #expect(t3.subtitleTracks[0].isForced)

        // Title 4: Zero-duration stub title marked cleanly without crashing.
        let t4 = fromRoot.titles[3]
        #expect(t4.titleIndex == 4)
        #expect(t4.titleSetNumber == 2)
        #expect(t4.isStub)
        #expect(t4.duration.rawPTS == 0)

        // Repeated cataloging cleans up libdvdread handles deterministically.
        for _ in 0..<5 {
            let repeated = try await PsychoFrameTools.catalogDVD(at: fixture.discRootURL)
            #expect(repeated.titles.count == 4)
        }
    }

    // MARK: - 2. Probe & Packet Indexing via FFmpeg dvdvideo

    @Test func probeAndPacketIndexWorkAcrossMultiVOBAndPTSReset() async throws {
        let fixture = try await SyntheticDVDFixture()
        let source = MediaSource.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 1)

        let probed = try await PsychoFrameTools.probe(source)
        #expect(probed.formatName == "dvdvideo")
        #expect(probed.codecName == "mpeg2video")
        #expect(probed.codedSize == VideoSize(width: 720, height: 480))
        #expect(probed.displayAspectRatio == Rational(4, 3))
        #expect(probed.timebase == Rational(1, 90_000))
        #expect(probed.isSourceInterlaced)
        #expect(probed.fieldOrder == .topFirst)
        #expect(probed.chapters.count == 2)
        #expect(probed.audioTracks.count == 2)
        #expect(probed.subtitleTracks.count == 1)
        #expect(probed.subtitleTracks[0].codec == "dvd_subtitle")

        // Verify PAL Title 3 probing as well.
        let palProbed = try await PsychoFrameTools.probe(.dvdTitle(folderURL: fixture.videoTSURL, titleIndex: 3))
        #expect(palProbed.codecName == "mpeg2video")
        #expect(palProbed.codedSize == VideoSize(width: 720, height: 576))
        #expect(palProbed.displayAspectRatio == Rational(16, 9))

        // Verify packet index spans both VTS_01_1.VOB and VTS_01_2.VOB monotonically across PTS reset.
        let index = try await PsychoFrameTools.indexVideoPackets(source)
        #expect(index.timebase == Rational(1, 90_000))
        try #require(index.count >= 70) // ~3.0 s at 29.97 fps spans both 1.5 s VOB files
        #expect(index.keyframeIndices.count >= 4)
        for idx in 1..<index.entries.count {
            #expect(index.entries[idx].pts >= index.entries[idx - 1].pts)
        }
        let spanSeconds = Double(index.entries.last!.pts - index.entries.first!.pts) / 90_000.0
        #expect(spanSeconds >= 2.5)
    }

    // MARK: - 3. Multi-VOB Playback, Raw Interlaced/RFF, GOP Step & VobSub CLUT

    @Test @MainActor func playbackForceSoftwareRawSteppingSeekingAndVobSubCLUT() async throws {
        let fixture = try await SyntheticDVDFixture()
        let source = MediaSource.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 1)

        // Zero-cost guard: controller without .videoTSDVD rejects .dvdTitle immediately.
        let disabledController = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        await #expect(throws: TimelineError.disabled(.videoTSCatalog)) {
            try await disabledController.load(source)
        }

        // Verify zero REEL_HOME writes during full DVD playback lifecycle without mutating process env.
        let homeBefore = try Self.temporaryHomeContents()

        let config = PsychoFrameConfiguration(
            enabledCapabilities: [
                .videoTSDVD,
                .packetIndex,
                .gopRingBuffer,
                .zeroCopyYCbCrFrameTap,
                .rawInterlacedSoftwareDecode,
                .frameTelemetry,
                .pipelineTelemetry,
                .headlessLumaFrameChecksum,
                .offClockFrameCapture,
            ],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        )
        #expect(config.engineSettings.environment.values["REEL_HOME"] == nil)
        let controller = PsychoFrameController(configuration: config)
        let info = try await controller.load(source)
        #expect(info.formatName == "dvdvideo")
        #expect(info.videoDecoder == .software)
        #expect(controller.activePipelineInfo?.decoderName == "mpeg2video")
        #expect(controller.activePipelineInfo?.isHardwareAccelerated == false)
        #expect(controller.isSourceInterlaced)
        let packetIndex = try #require(await controller.waitForPacketIndex())
        #expect(packetIndex.count >= 70)

        // Frame tap & GOP stepping: verify native YCbCr, ColorMetadata, interlaced flag, and RFF repeatPict.
        let firstSnap = try #require(await controller.currentFrameSnapshot())
        #expect(firstSnap.width == 720)
        #expect(firstSnap.height == 480)
        #expect(firstSnap.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(firstSnap.metadata.interlaced)
        #expect(firstSnap.metadata.topFieldFirst)
        #expect(firstSnap.lumaChecksum() != 0)

        var sawInterlaced = firstSnap.metadata.interlaced
        var sawRepeatPict = (firstSnap.metadata.repeatPict ?? 0) > 0
        var prevPTS = firstSnap.pts.rawPTS
        for _ in 0..<5 {
            let stepped = try #require(await controller.stepFrame(by: 1))
            #expect(stepped.pts.rawPTS > prevPTS)
            if stepped.metadata.interlaced {
                sawInterlaced = true
            }
            if (stepped.metadata.repeatPict ?? 0) > 0 {
                sawRepeatPict = true
            }
            prevPTS = stepped.pts.rawPTS
        }
        #expect(sawInterlaced)
        #expect(sawRepeatPict)

        // VobSub subtitle rendering with intact IFO PGC 16-color CLUT vivid-red palette + instant visibility toggle.
        let subTrack = try #require(controller.tracks?.subtitles.first)
        #expect(subTrack.format == .vobsub)
        guard case .embedded(let subStreamID) = subTrack.id else {
            Issue.record("Expected embedded VobSub stream ID")
            return
        }
        try await controller.selectSubtitleTrack(subStreamID)
        try await controller.seek(CMTime(seconds: 0.35, preferredTimescale: 1_000))
        let bitmap = try #require(await controller.currentSubtitleBitmap())
        #expect(bitmap.rect.width >= 100)
        #expect(bitmap.rect.height >= 20)
        let sampledRGB = try #require(Self.averageOpaqueRGB(in: bitmap.image))
        // Custom PGC CLUT palette[1] is vivid red (Y=81, Cr=240, Cb=90 -> R~255, G~0, B~0).
        #expect(sampledRGB.red > 180)
        #expect(sampledRGB.green < 60)
        #expect(sampledRGB.blue < 60)

        // Instant hide/show toggle without unloading the VobSub track.
        await controller.setSubtitleVisibility(embedded: false, liveOverride: true)
        #expect(await controller.currentSubtitleBitmap() == nil)
        await controller.setSubtitleVisibility(embedded: true, liveOverride: true)
        #expect(await controller.currentSubtitleBitmap() != nil)

        // Seek across the VOB / chapter boundary into Chapter 2 (VTS_01_2.VOB, post-PTS-reset).
        try await controller.seek(CMTime(seconds: 2.0, preferredTimescale: 1_000))
        let ch2Snap = try #require(await controller.currentFrameSnapshot())
        #expect(ch2Snap.pts.cmTime.seconds >= 1.5)

        // Play briefly across the second VOB and pause cleanly.
        await controller.play()
        try await Task.sleep(for: .milliseconds(120))
        await controller.pause()
        #expect(controller.clock.currentTime.seconds >= 1.5)

        await controller.close()
        #expect(try Self.temporaryHomeContents() == homeBefore)
    }

    // MARK: - 4. Lossless Single-Title DVD Export

    @Test func losslessDVDExportPreservesMPEG2PacketsChaptersAndVobSubCLUT() async throws {
        let fixture = try await SyntheticDVDFixture()
        let source = MediaSource.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 1)
        let sourceIndex = try await PsychoFrameTools.indexVideoPackets(source)

        // Full title export to .mkv
        let mkvURL = fixture.rootDirectory.appending(path: "title1-lossless.mkv")
        let progressValues = Mutex<[Double]>([])
        try await PsychoFrameTools.exportDVDTitleLossless(
            from: fixture.discRootURL,
            titleIndex: 1,
            angle: 1,
            to: mkvURL,
            progress: { value in progressValues.withLock { $0.append(value) } }
        )

        let reported = progressValues.withLock { $0 }
        #expect(reported.first == 0)
        #expect(reported.last == 1)

        let exportedProbe = try await PsychoFrameTools.probe(.file(mkvURL))
        #expect(exportedProbe.codecName == "mpeg2video")
        #expect(exportedProbe.codedSize == VideoSize(width: 720, height: 480))
        #expect(exportedProbe.isSourceInterlaced)
        #expect(exportedProbe.chapters.count == 2)
        #expect(exportedProbe.audioTracks.count == 2)
        #expect(exportedProbe.subtitleTracks.count == 1)
        #expect(exportedProbe.subtitleTracks[0].codec == "dvd_subtitle")

        let exportedIndex = try await PsychoFrameTools.indexVideoPackets(.file(mkvURL))
        #expect(exportedIndex.count == sourceIndex.count)

        // Verify exported MKV preserves the VobSub 16-color CLUT palette extradata intact.
        let decodedSubs = try BitmapSubtitles.decodeAll(
            url: mkvURL,
            streamIndex: exportedProbe.subtitleTracks[0].streamIndex
        )
        let activeSet = try #require(decodedSubs.timeline.active(at: .milliseconds(350)))
        let subRect = try #require(activeSet.rects.first)
        let exportedRGB = try #require(Self.averageOpaqueRGB(in: subRect.image))
        #expect(exportedRGB.red > 180)
        #expect(exportedRGB.green < 60)
        #expect(exportedRGB.blue < 60)

        // Chapter-subset export (Chapter 2 only)
        let ch2URL = fixture.rootDirectory.appending(path: "title1-ch2.mkv")
        try await PsychoFrameTools.exportDVDTitleLossless(
            from: fixture.discRootURL,
            titleIndex: 1,
            chapterRange: 2...2,
            to: ch2URL
        )
        let ch2Index = try await PsychoFrameTools.indexVideoPackets(.file(ch2URL))
        #expect(ch2Index.count > 20)
        #expect(ch2Index.count < exportedIndex.count)

        // MPEG-TS secondary export target
        let tsURL = fixture.rootDirectory.appending(path: "title1-lossless.ts")
        try await PsychoFrameTools.exportDVDTitleLossless(
            from: fixture.discRootURL,
            titleIndex: 1,
            to: tsURL
        )
        let tsProbe = try await PsychoFrameTools.probe(.file(tsURL))
        #expect(tsProbe.codecName == "mpeg2video")
        #expect(tsProbe.audioTracks.count == 2)

        // Cancelled export fails cleanly with CancellationError and leaves no destination file.
        let cancelURL = fixture.rootDirectory.appending(path: "cancelled.mkv")
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await PsychoFrameTools.exportDVDTitleLossless(
                from: fixture.discRootURL,
                titleIndex: 1,
                to: cancelURL
            )
        }
        await #expect(throws: CancellationError.self) {
            try await cancelledTask.value
        }
        #expect(!FileManager.default.fileExists(atPath: cancelURL.path(percentEncoded: false)))
    }

    // MARK: - 5. Error Handling, CSS Detection & LGPL Flavor Seam

    @Test func typedErrorsForInvalidFoldersOutOfRangeCSSAndLGPLFlavor() async throws {
        let fixture = try await SyntheticDVDFixture()

        // Missing directory
        let missing = fixture.rootDirectory.appending(path: "DoesNotExist", directoryHint: .isDirectory)
        await #expect {
            try await PsychoFrameTools.catalogDVD(at: missing)
        } throws: { error in
            if case PsychoFrameError.invalidDVDFolder = error { return true }
            return false
        }

        // Empty directory without VIDEO_TS.IFO
        let empty = fixture.rootDirectory.appending(path: "EmptyDir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        await #expect {
            try await PsychoFrameTools.catalogDVD(at: empty)
        } throws: { error in
            if case PsychoFrameError.invalidDVDFolder = error { return true }
            return false
        }

        // Corrupt VIDEO_TS.IFO
        let corrupt = fixture.rootDirectory.appending(path: "CorruptDVD", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("NOT_A_VALID_IFO".utf8).write(to: corrupt.appending(path: "VIDEO_TS.IFO"))
        await #expect {
            try await PsychoFrameTools.catalogDVD(at: corrupt)
        } throws: { error in
            if case PsychoFrameError.invalidDVDFolder = error { return true }
            return false
        }

        // Out-of-range titleIndex, angle, and chapterRange
        await #expect(throws: PsychoFrameError.dvdTitleOutOfRange(requested: 99, available: 4)) {
            try await PsychoFrameTools.probe(.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 99))
        }
        await #expect(throws: PsychoFrameError.dvdTitleOutOfRange(requested: 0, available: 4)) {
            try await PsychoFrameTools.probe(.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 0))
        }
        await #expect(throws: PsychoFrameError.dvdAngleOutOfRange(requested: 2, available: 1)) {
            try await PsychoFrameTools.probe(.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 1, angle: 2))
        }
        let dummyOut = fixture.rootDirectory.appending(path: "bad-chapter.mkv")
        await #expect(throws: PsychoFrameError.dvdChapterRangeInvalid(requested: 1...9, available: 2)) {
            try await PsychoFrameTools.exportDVDTitleLossless(
                from: fixture.discRootURL,
                titleIndex: 1,
                chapterRange: 1...9,
                to: dummyOut
            )
        }

        // Stub title rejects playback/probe cleanly
        await #expect {
            try await PsychoFrameTools.probe(.dvdTitle(folderURL: fixture.discRootURL, titleIndex: 4))
        } throws: { error in
            if case PsychoFrameError.dvdReadFailed = error { return true }
            return false
        }

        // Explicit missing libdvdcss path never fails the probe helper.
        let missingCSS = fixture.rootDirectory.appending(path: "nonexistent-libdvdcss.2.dylib")
        let cssStatus = PsychoFrameTools.probeDVDCSSLibrary(at: missingCSS)
        #expect(!cssStatus.available)
        #expect(cssStatus.libraryURL == nil)

        // CSS-scrambled VOB triggers encrypted detection & typed error when libdvdcss is unavailable.
        let encryptedDisc = try fixture.makeCSSEncryptedCopy()
        let encCatalog = try await PsychoFrameTools.catalogDVD(at: encryptedDisc, dvdCSSLibraryPath: missingCSS)
        #expect(encCatalog.titles[0].isCSSEncrypted)
        if !encCatalog.dvdCSSAvailable {
            await #expect {
                try await DVDProviderRegistry.provider(for: .gpl).exportTitleLossless(
                    from: encryptedDisc,
                    titleIndex: 1,
                    angle: 1,
                    chapterRange: nil,
                    to: fixture.rootDirectory.appending(path: "encrypted.mkv"),
                    dvdCSSLibraryPath: missingCSS,
                    progress: nil
                )
            } throws: { error in
                if case PsychoFrameError.dvdEncryptedRequiresCSS = error { return true }
                return false
            }
        }

        // Option C LGPL build-flavor seam: fails cleanly with PsychoFrameError.dvdUnsupportedInBuildFlavor.
        let lgpl = DVDProviderRegistry.provider(for: .lgpl)
        #expect(!lgpl.probeDVDCSSLibrary(at: nil).available)
        #expect(throws: PsychoFrameError.dvdUnsupportedInBuildFlavor) {
            try lgpl.catalogDVD(at: fixture.discRootURL, dvdCSSLibraryPath: nil)
        }
        #expect(throws: PsychoFrameError.dvdUnsupportedInBuildFlavor) {
            try lgpl.prepareTitleOpen(
                folderURL: fixture.discRootURL,
                titleIndex: 1,
                angle: 1,
                chapterRange: nil,
                preindex: true,
                trim: true,
                dvdCSSLibraryPath: nil
            )
        }
        await #expect(throws: PsychoFrameError.dvdUnsupportedInBuildFlavor) {
            try await lgpl.exportTitleLossless(
                from: fixture.discRootURL,
                titleIndex: 1,
                angle: 1,
                chapterRange: nil,
                to: fixture.rootDirectory.appending(path: "lgpl.mkv"),
                dvdCSSLibraryPath: nil,
                progress: nil
            )
        }
    }

    // MARK: - Helpers

    private static func temporaryHomeContents() throws -> [String]? {
        guard let path = ProcessInfo.processInfo.environment["REEL_HOME"],
              path.hasPrefix(URL.temporaryDirectory.path(percentEncoded: false)),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return try FileManager.default.contentsOfDirectory(atPath: path).sorted()
    }

    private static func averageOpaqueRGB(in image: CGImage) -> (red: Double, green: Double, blue: Double)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var count = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[offset + 3])
            guard alpha >= 200 else { continue }
            sumR += Double(pixels[offset]) * 255.0 / Double(alpha)
            sumG += Double(pixels[offset + 1]) * 255.0 / Double(alpha)
            sumB += Double(pixels[offset + 2]) * 255.0 / Double(alpha)
            count += 1
        }
        guard count > 0 else { return nil }
        return (sumR / Double(count), sumG / Double(count), sumB / Double(count))
    }
}

extension DVDVideoTests {
    @Test @MainActor func pairedSelectionKeepsTheWholeDiscAndTargetsSecondSet() async throws {
        let dvd = try await SyntheticDVDFixture()
        defer { withExtendedLifetime(dvd) {} }
        let urls = ["VTS_02_0.BUP", "VTS_02_1.VOB", "VTS_02_0.IFO"].map { dvd.videoTSURL.appending(path: $0) }
        for selection in [urls, [urls[0]], [urls[2]]] {
            let result = try await DVDFolderResolver.resolve(selection)
            #expect(result.preferredTitleSetNumber == 2)
            #expect(result.catalog?.titles.count == 4)
            #expect(result.source == .dvdTitle(folderURL: dvd.discRootURL, titleIndex: 3))
            #expect(result.staging == nil)
        }
    }

    @Test @MainActor func standaloneSetUsesSymlinksAndPreservesPaletteUntilTeardown() async throws {
        let dvd = try await SyntheticDVDFixture()
        defer { withExtendedLifetime(dvd) {} }
        let manager = FileManager.default
        let folder = dvd.videoTSURL
        try manager.removeItem(at: folder.appending(path: "VIDEO_TS.IFO"))
        let urls = ["VTS_01_0.BUP", "VTS_01_0.IFO", "VTS_01_1.VOB"].map { folder.appending(path: $0) }
        let result = try await DVDFolderResolver.resolve(urls)
        let catalog = try #require(result.catalog)
        #expect(catalog.titles.count == 2)
        #expect(catalog.titles.first?.chapters.count == 2)
        let root = catalog.rootURL
        for suffix in ["0.IFO", "0.BUP", "1.VOB", "2.VOB"] {
            let name = "VTS_01_" + suffix
            let link = catalog.videoTSURL.appending(path: name)
            let destination = try manager.destinationOfSymbolicLink(atPath: link.path)
            #expect(
                URL(filePath: destination).standardizedFileURL.resolvingSymlinksInPath()
                    == folder.appending(path: name).standardizedFileURL.resolvingSymlinksInPath()
            )
        }
        let settings = PsychoFrameConfiguration(enabledCapabilities: [.videoTSCatalog, .frameTap],
                                                decoderPolicy: .forceSoftwareRaw, audioOutputEnabled: false)
        let controller = PsychoFrameController(configuration: settings)
        let info = try await controller.load(result)
        #expect(info.formatName == "dvdvideo")
        let track = try #require(info.subtitleTracks.first)
        try await controller.selectSubtitleTrack(track.streamIndex)
        try await controller.seek(CMTime(value: 350, timescale: 1_000))
        let bitmap = try #require(await controller.currentSubtitleBitmap())
        let rgb = try #require(Self.averageOpaqueRGB(in: bitmap.image))
        #expect(rgb.red > 180 && rgb.green < 60 && rgb.blue < 60)
        await controller.play()
        try await waitForTimeline { controller.clock.currentTime.seconds > 0.45 }
        await controller.pause()
        let replacement = PsychoFrameController(configuration: settings)
        try await replacement.load(result.selectingTitle(1))
        await controller.close()
        #expect(manager.fileExists(atPath: root.path))
        await replacement.teardown()
        #expect(!manager.fileExists(atPath: root.path))
        #expect(manager.fileExists(atPath: urls[2].path))

        let backup = try await DVDFolderResolver.resolve([folder.appending(path: "VTS_02_0.BUP")])
        let mapped = try #require(backup.catalog)
        #expect(mapped.titles.first?.videoStandard == .pal)
        #expect(mapped.titles.first?.titleSetNumber == 1)
        try await controller.load(backup)
        await controller.close()
        #expect(!manager.fileExists(atPath: mapped.rootURL.path))
    }

    @Test @MainActor func unpairedVOBOpensAsProgramStream() async throws {
        let files = try Fixtures()
        defer { withExtendedLifetime(files) {} }
        let url = try await files.make("VTS_01_1.VOB", [
            "-f", "lavfi", "-i", "testsrc2=s=160x96:r=25:d=1", "-c:v", "mpeg2video", "-f", "vob"
        ])
        let result = try await DVDFolderResolver.resolve([url])
        #expect(result.source == .file(url))
        #expect(result.catalog == nil)
        let controller = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        let info = try await controller.load(result)
        #expect(info.formatName == "mpeg")
        await controller.teardown()
    }
}
