import CoreGraphics
import CoreMedia
import CoreVideo
import CReelDeps
import Foundation
@testable import PsychoFrame
import QuartzCore
import ReelCore
@testable import ReelEngine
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

    // MARK: - 6. M8E Fragmented DVD SPU Reassembly, Multi-Pack ISO Subtitles & Multipart Selection

    @Test func fragmentedSPUReassemblyDropsOrphansAndDecodesVividCLUT() throws {
        // Build a 4,354-byte SPU spanning 3 DVD PES-sized chunks (2,019 + 2,024 + 311 bytes).
        let openEndedSPU = SyntheticDVDFixture.makeMultiPackVobSubSPUPayload(stopDelayUnits: nil)
        #expect(openEndedSPU.count > 4_000)

        let chunk1 = Data(openEndedSPU[0..<2_019])
        let chunk2 = Data(openEndedSPU[2_019..<4_043])
        let chunk3 = Data(openEndedSPU[4_043..<openEndedSPU.count])

        // Verify reassembler handles orphans, corrupt command offsets, interrupted SPUs, and reset.
        var reassembler = DVDSubpictureReassembler()
        let orphanNoPTS = SubtitleSourcePacket(data: chunk2, pts: nil, duration: 0)
        #expect(reassembler.push(orphanNoPTS).isEmpty)
        #expect(!reassembler.hasPartialBuffer)

        // Corrupt SPU whose DCSQ next_cmd_pos points backward (< cmd_pos), which would log
        // "[dvdsub] Invalid command offset" if passed to avcodec_decode_subtitle2.
        var corruptSPU = Data(repeating: 0x00, count: 32)
        corruptSPU[0] = 0x00; corruptSPU[1] = 32 // spuSize = 32
        corruptSPU[2] = 0x00; corruptSPU[3] = 20 // cmdOffset = 20
        corruptSPU[20] = 0x00; corruptSPU[21] = 0x00 // date = 0
        corruptSPU[22] = 0x00; corruptSPU[23] = 4 // next_cmd_pos = 4 < 20 (invalid!)
        #expect(reassembler.push(SubtitleSourcePacket(data: corruptSPU, pts: 9_000, duration: 0)).isEmpty)
        #expect(!reassembler.hasPartialBuffer)

        // Truncated SPU at PTS 18,000 interrupted by a fresh SPU at PTS 90,000.
        #expect(reassembler.push(SubtitleSourcePacket(data: chunk1, pts: 18_000, duration: 0)).isEmpty)
        #expect(reassembler.hasPartialBuffer)
        #expect(reassembler.push(SubtitleSourcePacket(data: chunk1, pts: 90_000, duration: 0)).isEmpty)
        #expect(reassembler.push(SubtitleSourcePacket(data: chunk2, pts: nil, duration: 0)).isEmpty)
        let assembled = reassembler.push(SubtitleSourcePacket(data: chunk3, pts: nil, duration: 0))
        #expect(assembled.count == 1)
        #expect(assembled[0].pts == 90_000)
        #expect(assembled[0].data == openEndedSPU)
        #expect(!reassembler.hasPartialBuffer)

        // Reset flushes partial buffers cleanly on seek or track switch.
        #expect(reassembler.push(SubtitleSourcePacket(data: chunk1, pts: 180_000, duration: 0)).isEmpty)
        #expect(reassembler.hasPartialBuffer)
        reassembler.reset()
        #expect(!reassembler.hasPartialBuffer)

        // Feed fragmented PES chunks through EmbeddedSubtitleStream with a real dvdsub decoder
        // whose extradata carries ONLY the 16-color PGC CLUT palette (no size: header, matching dvdvideo).
        let parameters = try Self.makeVobSubParametersWithVividRedCLUT()
        let track = EmbeddedSubtitleTrack(
            store: PacketStore(videoStreamIndex: 0),
            parameters: parameters,
            format: .vobsub,
            matroska: false,
            title: nil,
            language: "eng",
            origin: .zero,
            source: .file(URL(filePath: "/tmp/synthetic.vob")),
            cssPath: nil,
            fallbackCanvasWidth: 720,
            fallbackCanvasHeight: 480
        )
        let stream = try EmbeddedSubtitleStream(track)
        stream.consumeVobSub(orphanNoPTS)
        stream.consumeVobSub(SubtitleSourcePacket(data: corruptSPU, pts: 9_000, duration: 0))
        stream.consumeVobSub(SubtitleSourcePacket(data: chunk1, pts: 18_000, duration: 0))
        stream.consumeVobSub(SubtitleSourcePacket(data: chunk1, pts: 90_000, duration: 0))
        stream.consumeVobSub(SubtitleSourcePacket(data: chunk2, pts: nil, duration: 0))
        stream.consumeVobSub(SubtitleSourcePacket(data: chunk3, pts: nil, duration: 0))

        let active = try #require(stream.timeline.active(at: .milliseconds(1_200)))
        #expect(active.canvasWidth == 720)
        #expect(active.canvasHeight == 480)
        let rect = try #require(active.rects.first)
        #expect(rect.rect == PixelRect(x: 180, y: 340, width: 180, height: 48))
        let rgb = try #require(Self.averageOpaqueRGB(in: rect.image))
        #expect(rgb.red > 180 && rgb.green < 60 && rgb.blue < 60)

        // Explicit STP_DSP-only clear SPU at t = 2.0s (PTS 180,000) clears the open-ended subtitle.
        let clearSPU = Self.makeStopDisplayClearSPU()
        stream.consumeVobSub(SubtitleSourcePacket(data: clearSPU, pts: 180_000, duration: 0))
        #expect(stream.timeline.active(at: .milliseconds(1_900)) != nil)
        #expect(stream.timeline.active(at: .milliseconds(2_100)) == nil)
    }

    @Test @MainActor func multiPackDVDISOSubtitlesDisplayAcrossPlaybackSeeksAndScaleToCanvas() async throws {
        let dvd = try await SyntheticDVDFixture(multiPackVobSub: true)
        let files = try Fixtures()
        defer { withExtendedLifetime((dvd, files)) {} }

        // Build a real UDF 1.02 DVD .iso with contiguous VTS_01_1.VOB (3-pack SPUs in both cells).
        let stage = files.directory.appending(path: "MultiPackDisc", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: dvd.discRootURL, to: stage)
        let vob1 = stage.appending(path: "VIDEO_TS/VTS_01_1.VOB")
        let vob2 = stage.appending(path: "VIDEO_TS/VTS_01_2.VOB")
        try (Data(contentsOf: vob1) + Data(contentsOf: vob2)).write(to: vob1)
        try FileManager.default.removeItem(at: vob2)
        let isoURL = files.directory.appending(path: "MultiPackSubs.iso")
        try await files.run("hdiutil", [
            "makehybrid", "-quiet", "-udf", "-udf-version", "1.02",
            "-o", isoURL.path, stage.path,
        ])

        let config = PsychoFrameConfiguration(
            enabledCapabilities: [.videoTSCatalog, .frameTap, .subtitleBoundingRects, .offClockFrameCapture],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        )
        let controller = PsychoFrameController(configuration: config)

        // Attach a Retina-sized 1440x1080 overlay layer so 720x480 canvas scaling is exercised.
        let overlayLayer = CALayer()
        overlayLayer.bounds = CGRect(x: 0, y: 0, width: 720, height: 540)
        overlayLayer.contentsScale = 2.0
        controller.attach(subtitleLayer: overlayLayer)
        controller.updateViewportContainerSize(CGSize(width: 720, height: 540))

        let selection = try await DVDFolderResolver.resolve([isoURL])
        let info = try await controller.load(selection)
        #expect(info.formatName == "dvdvideo")
        let subTrack = try #require(info.subtitleTracks.first)
        try await controller.selectSubtitleTrack(subTrack.streamIndex)

        // Chapter 1: 3-pack 4,354-byte SPU (no PTS on continuation packs #2 and #3).
        try await controller.seek(CMTime(value: 350, timescale: 1_000))
        let ch1Bitmap = try #require(await controller.currentSubtitleBitmap())
        let ch1RGB = try #require(Self.averageOpaqueRGB(in: ch1Bitmap.image))
        #expect(ch1RGB.red > 180 && ch1RGB.green < 60 && ch1RGB.blue < 60)

        // Verify normalized rect maps 720x480 SPU box (180..360, 340..388) accurately across the
        // 1440x1080 Retina viewport instead of collapsing to 1:1 top-left coordinates.
        let box = try #require(controller.renderedSubtitleRects.first).normalizedRect
        #expect(abs(box.minX - (180.0 / 720.0)) < 0.02)
        #expect(abs(box.width - (180.0 / 720.0)) < 0.02)
        #expect(abs(box.minY - (340.0 / 480.0)) < 0.02)
        #expect(abs(box.height - (48.0 / 480.0)) < 0.02)

        // Active playback preserves the displayed DVD subtitle without errors.
        await controller.play()
        try await waitForTimeline { controller.clock.currentTime.seconds > 0.50 }
        #expect(await controller.currentSubtitleBitmap() != nil)
        await controller.pause()

        // Seek across the VOB/chapter PTS reset into Chapter 2 and verify Chapter 2's 3-pack SPU.
        let ch2Start = try #require(selection.catalog?.titles.first?.chapters.dropFirst().first?.startTime.cmTime)
        try await controller.seek(CMTimeAdd(ch2Start, CMTime(value: 350, timescale: 1_000)))
        let ch2Bitmap = try #require(await controller.currentSubtitleBitmap())
        let ch2RGB = try #require(Self.averageOpaqueRGB(in: ch2Bitmap.image))
        #expect(ch2RGB.red > 180 && ch2RGB.green < 60 && ch2RGB.blue < 60)

        // Off-clock capture with subtitles composites the multi-pack VobSub onto the frame.
        let plain = try await controller.captureFrame(atMs: 350)
        let captioned = try await controller.captureFrame(atMs: 350, includeSubtitles: true)
        #expect(!CFEqual(try #require(plain.dataProvider?.data), try #require(captioned.dataProvider?.data)))
        await controller.teardown()

        // Confirm MKV VobSub export still decodes cleanly with zero regression.
        let exportedMKV = files.directory.appending(path: "multipack-vobsub.mkv")
        try await PsychoFrameTools.exportDVDTitleLossless(from: isoURL, titleIndex: 1, to: exportedMKV)
        let mkvController = PsychoFrameController(configuration: config)
        let mkvInfo = try await mkvController.load(.file(exportedMKV))
        let mkvSub = try #require(mkvInfo.subtitleTracks.first)
        try await mkvController.selectSubtitleTrack(mkvSub.streamIndex)
        try await mkvController.seek(CMTime(value: 350, timescale: 1_000))
        let mkvBitmap = try #require(await mkvController.currentSubtitleBitmap())
        let mkvRGB = try #require(Self.averageOpaqueRGB(in: mkvBitmap.image))
        #expect(mkvRGB.red > 180 && mkvRGB.green < 60 && mkvRGB.blue < 60)
        await mkvController.teardown()
    }

    @Test @MainActor func multipartLowercaseBUP_IFO_VOBPreservesMenuNumberingSiblingsAndCaseInsensitivity() async throws {
        let dvd = try await SyntheticDVDFixture()
        let manager = FileManager.default
        defer { withExtendedLifetime(dvd) {} }

        let settings = PsychoFrameConfiguration(
            enabledCapabilities: [.videoTSCatalog, .frameTap],
            decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false
        )

        // Subcase 1: Standalone lowercase set WITH menu _0.VOB AND un-dropped sibling _2.VOB + .DS_Store.
        let standalone = dvd.rootDirectory.appending(path: "LooseLowercaseVTS1", directoryHint: .isDirectory)
        try manager.createDirectory(at: standalone, withIntermediateDirectories: true)
        for name in ["VTS_01_0.BUP", "VTS_01_0.IFO", "VTS_01_1.VOB", "VTS_01_2.VOB"] {
            try manager.copyItem(
                at: dvd.videoTSURL.appending(path: name),
                to: standalone.appending(path: name.lowercased())
            )
        }
        // Distinct 4 KiB menu VOB at vts_01_0.vob (must stay VTS_01_0.VOB and NEVER shift to _1.VOB).
        let menuVOB = standalone.appending(path: "vts_01_0.vob")
        try Data(repeating: 0x00, count: 4_096).write(to: menuVOB)
        let dsStore = standalone.appending(path: ".DS_Store")
        try Data([0x00, 0x00, 0x00, 0x01]).write(to: dsStore)

        // Drop only vts_01_0.bup + vts_01_0.ifo + vts_01_0.vob + vts_01_1.vob (plus .DS_Store).
        let dropped = [
            "vts_01_0.bup", "vts_01_0.ifo", "vts_01_0.vob", "vts_01_1.vob", ".DS_Store",
        ].map { standalone.appending(path: $0) }
        let resolved1 = try await DVDFolderResolver.resolve(dropped)
        let catalog1 = try #require(resolved1.catalog)
        let stagedRoot1 = catalog1.rootURL
        for (upper, lower) in [
            ("VTS_01_0.BUP", "vts_01_0.bup"),
            ("VTS_01_0.IFO", "vts_01_0.ifo"),
            ("VTS_01_0.VOB", "vts_01_0.vob"),
            ("VTS_01_1.VOB", "vts_01_1.vob"),
            ("VTS_01_2.VOB", "vts_01_2.vob"),
        ] {
            let link = catalog1.videoTSURL.appending(path: upper)
            let dest = try manager.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
            #expect(
                URL(filePath: dest).standardizedFileURL.resolvingSymlinksInPath()
                    == standalone.appending(path: lower).standardizedFileURL.resolvingSymlinksInPath()
            )
        }
        let player1 = PsychoFrameController(configuration: settings)
        let info1 = try await player1.load(resolved1)
        #expect(info1.formatName == "dvdvideo")
        // Verify playback spans BOTH _1.VOB (with red VobSub) AND auto-included _2.VOB (post-1.5s).
        let sub1 = try #require(info1.subtitleTracks.first)
        try await player1.selectSubtitleTrack(sub1.streamIndex)
        try await player1.seek(CMTime(value: 350, timescale: 1_000))
        let bmp1 = try #require(await player1.currentSubtitleBitmap())
        let rgb1 = try #require(Self.averageOpaqueRGB(in: bmp1.image))
        #expect(rgb1.red > 180 && rgb1.green < 60 && rgb1.blue < 60)
        try await player1.seek(CMTime(seconds: 2.0, preferredTimescale: 1_000))
        let ch2Frame = try #require(await player1.currentFrameSnapshot())
        #expect(ch2Frame.pts.cmTime.seconds >= 1.5)
        await player1.teardown()
        #expect(!manager.fileExists(atPath: stagedRoot1.path(percentEncoded: false)))

        // Subcase 2: Non-01 standalone lowercase vts_02_0.* + vts_02_0.vob + vts_02_1.vob (only _0 + _1)
        // plus corrupt vts_02_0.ifo fallback to vts_02_0.bup, and 0-chapter stub title in VTS_PTT_SRPT.
        let standalone2 = dvd.rootDirectory.appending(path: "LooseLowercaseVTS2", directoryHint: .isDirectory)
        try manager.createDirectory(at: standalone2, withIntermediateDirectories: true)
        try manager.copyItem(
            at: dvd.videoTSURL.appending(path: "VTS_02_0.BUP"),
            to: standalone2.appending(path: "vts_02_0.bup")
        )
        // Corrupt IFO forces automatic fallback to valid vts_02_0.bup.
        try Data("CORRUPT".utf8).write(to: standalone2.appending(path: "vts_02_0.ifo"))
        try Data(repeating: 0x00, count: 4_096).write(to: standalone2.appending(path: "vts_02_0.vob"))
        try manager.copyItem(
            at: dvd.videoTSURL.appending(path: "VTS_02_1.VOB"),
            to: standalone2.appending(path: "vts_02_1.vob")
        )
        let resolved2 = try await DVDFolderResolver.resolve([
            standalone2.appending(path: "vts_02_0.ifo"),
            standalone2.appending(path: "vts_02_1.vob"),
        ])
        let catalog2 = try #require(resolved2.catalog)
        let stagedRoot2 = catalog2.rootURL
        #expect(catalog2.titles.first?.videoStandard == .pal)
        #expect(catalog2.titles.first?.titleSetNumber == 1)
        #expect(manager.fileExists(atPath: catalog2.videoTSURL.appending(path: "VTS_01_0.VOB").path(percentEncoded: false)))
        #expect(manager.fileExists(atPath: catalog2.videoTSURL.appending(path: "VTS_01_1.VOB").path(percentEncoded: false)))
        #expect(!manager.fileExists(atPath: catalog2.videoTSURL.appending(path: "VTS_01_2.VOB").path(percentEncoded: false)))
        let player2 = PsychoFrameController(configuration: settings)
        let info2 = try await player2.load(resolved2)
        #expect(info2.videoStream?.video?.height == 576)
        await player2.teardown()
        #expect(!manager.fileExists(atPath: stagedRoot2.path(percentEncoded: false)))

        // Subcase 2a: Non-01 multi-VOB standalone lowercase set (vts_02_0.* + vts_02_1.vob + vts_02_2.vob).
        let standalone2Multi = dvd.rootDirectory.appending(path: "LooseLowercaseVTS2Multi", directoryHint: .isDirectory)
        try manager.createDirectory(at: standalone2Multi, withIntermediateDirectories: true)
        for (src, dst) in [
            ("VTS_01_0.BUP", "vts_02_0.bup"),
            ("VTS_01_0.IFO", "vts_02_0.ifo"),
            ("VTS_01_1.VOB", "vts_02_1.vob"),
            ("VTS_01_2.VOB", "vts_02_2.vob"),
        ] {
            try manager.copyItem(at: dvd.videoTSURL.appending(path: src), to: standalone2Multi.appending(path: dst))
        }
        try Data(repeating: 0x00, count: 4_096).write(to: standalone2Multi.appending(path: "vts_02_0.vob"))
        let resolved2Multi = try await DVDFolderResolver.resolve([
            standalone2Multi.appending(path: "vts_02_0.ifo"),
            standalone2Multi.appending(path: "vts_02_1.vob"),
        ])
        let catalog2Multi = try #require(resolved2Multi.catalog)
        let stagedRoot2Multi = catalog2Multi.rootURL
        for (upper, lower) in [
            ("VTS_01_0.BUP", "vts_02_0.bup"),
            ("VTS_01_0.IFO", "vts_02_0.ifo"),
            ("VTS_01_0.VOB", "vts_02_0.vob"),
            ("VTS_01_1.VOB", "vts_02_1.vob"),
            ("VTS_01_2.VOB", "vts_02_2.vob"),
        ] {
            let link = catalog2Multi.videoTSURL.appending(path: upper)
            let dest = try manager.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
            #expect(
                URL(filePath: dest).standardizedFileURL.resolvingSymlinksInPath()
                    == standalone2Multi.appending(path: lower).standardizedFileURL.resolvingSymlinksInPath()
            )
        }
        let player2Multi = PsychoFrameController(configuration: settings)
        let info2Multi = try await player2Multi.load(resolved2Multi)
        #expect(info2Multi.formatName == "dvdvideo")
        try await player2Multi.seek(CMTime(seconds: 2.0, preferredTimescale: 1_000))
        let multiVOBFrame = try #require(await player2Multi.currentFrameSnapshot())
        #expect(multiVOBFrame.pts.cmTime.seconds >= 1.5)
        await player2Multi.teardown()
        #expect(!manager.fileExists(atPath: stagedRoot2Multi.path(percentEncoded: false)))

        // Subcase 2b: Commercial-DVD quirk: VTS_PTT_SRPT containing a 0-chapter stub title.
        let quirkyDir = dvd.rootDirectory.appending(path: "QuirkyPTT", directoryHint: .isDirectory)
        try manager.createDirectory(at: quirkyDir, withIntermediateDirectories: true)
        var quirkyIFO = try Data(contentsOf: dvd.videoTSURL.appending(path: "VTS_01_0.IFO"))
        // Sector 1 is VTS_PTT_SRPT: 2 titles; set Title 2's start offset equal to size (0 chapters).
        let pttSector = 2_048
        let pttSize = (Int(quirkyIFO[pttSector + 4]) << 24)
            | (Int(quirkyIFO[pttSector + 5]) << 16)
            | (Int(quirkyIFO[pttSector + 6]) << 8)
            | Int(quirkyIFO[pttSector + 7]) + 1
        quirkyIFO[pttSector + 12] = UInt8((pttSize >> 24) & 0xFF)
        quirkyIFO[pttSector + 13] = UInt8((pttSize >> 16) & 0xFF)
        quirkyIFO[pttSector + 14] = UInt8((pttSize >> 8) & 0xFF)
        quirkyIFO[pttSector + 15] = UInt8(pttSize & 0xFF)
        try quirkyIFO.write(to: quirkyDir.appending(path: "vts_01_0.ifo"))
        try quirkyIFO.write(to: quirkyDir.appending(path: "vts_01_0.bup"))
        try manager.copyItem(
            at: dvd.videoTSURL.appending(path: "VTS_01_1.VOB"),
            to: quirkyDir.appending(path: "vts_01_1.vob")
        )
        try manager.copyItem(
            at: dvd.videoTSURL.appending(path: "VTS_01_2.VOB"),
            to: quirkyDir.appending(path: "vts_01_2.vob")
        )
        let resolvedQuirky = try await DVDFolderResolver.resolve([
            quirkyDir.appending(path: "vts_01_0.ifo"),
            quirkyDir.appending(path: "vts_01_1.vob"),
        ])
        let quirkyRoot = try #require(resolvedQuirky.catalog).rootURL
        let playerQuirky = PsychoFrameController(configuration: settings)
        let quirkyInfo = try await playerQuirky.load(resolvedQuirky)
        #expect(quirkyInfo.formatName == "dvdvideo")
        await playerQuirky.teardown()
        #expect(!manager.fileExists(atPath: quirkyRoot.path(percentEncoded: false)))

        // Subcase 3: Case A with lowercase video_ts.ifo inside both lowercase video_ts/ and mixed-case Video_TS/.
        for (idx, folderName) in ["video_ts", "Video_TS"].enumerated() {
            let discRoot = dvd.rootDirectory.appending(path: "LowerDisc-\(idx)-\(folderName)", directoryHint: .isDirectory)
            let subDir = discRoot.appending(path: folderName, directoryHint: .isDirectory)
            try manager.createDirectory(at: subDir, withIntermediateDirectories: true)
            for item in try manager.contentsOfDirectory(at: dvd.videoTSURL, includingPropertiesForKeys: nil) {
                try manager.copyItem(at: item, to: subDir.appending(path: item.lastPathComponent.lowercased()))
            }
            let selection = try await DVDFolderResolver.resolve([
                subDir.appending(path: "vts_02_0.bup"),
                subDir.appending(path: "vts_02_0.ifo"),
                subDir.appending(path: "vts_02_1.vob"),
            ])
            #expect(selection.preferredTitleSetNumber == 2)
            #expect(selection.catalog?.titles.count == 4)
            if case .dvdTitle(_, let titleIndex, _) = selection.source {
                #expect(titleIndex == 3)
            } else {
                Issue.record("Expected DVD title source for \(folderName)")
            }
            if folderName == "video_ts" {
                #expect(selection.staging == nil)
            } else {
                // Mixed-case Video_TS stages canonical uppercase symlinks for case-sensitive SMB/ZFS safety.
                #expect(selection.staging != nil)
            }
            let stagedPath = selection.staging?.root
            let player = PsychoFrameController(configuration: settings)
            let info = try await player.load(selection)
            #expect(info.videoStream?.video?.height == 576)
            await player.teardown()
            if let stagedPath {
                #expect(!manager.fileExists(atPath: stagedPath.path(percentEncoded: false)))
            }
        }
    }

    private static func makeVobSubParametersWithVividRedCLUT() throws -> CodecParameters {
        guard let fmt = avformat_alloc_context() else {
            throw EngineError.openFailed("avformat_alloc_context failed")
        }
        defer { avformat_free_context(fmt) }
        guard let stream = avformat_new_stream(fmt, nil) else {
            throw EngineError.openFailed("avformat_new_stream failed")
        }
        stream.pointee.index = 1
        stream.pointee.time_base = AVRational(num: 1, den: 90_000)
        stream.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        stream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_DVD_SUBTITLE
        // Match dvdvideo_subp_stream_add: palette line ONLY (no size: header).
        // Index 0 = black, Index 1 = vivid red (ff0000), Index 2 = white.
        let palette = "palette: 000000, ff0000, ffffff, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000\n"
        let bytes = Array(palette.utf8)
        let extra = av_mallocz(bytes.count + Int(AV_INPUT_BUFFER_PADDING_SIZE))?.assumingMemoryBound(to: UInt8.self)
        guard let extra else { throw EngineError.openFailed("extradata alloc failed") }
        bytes.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress { extra.update(from: base, count: buf.count) }
        }
        stream.pointee.codecpar.pointee.extradata = extra
        stream.pointee.codecpar.pointee.extradata_size = Int32(bytes.count)
        return try CodecParameters(copying: stream)
    }

    private static func makeStopDisplayClearSPU() -> Data {
        // 10-byte SPU containing only DCSQ #0 with STP_DSP (0x02) + CMD_END (0xFF).
        Data([
            0x00, 0x0A, // spuSize = 10
            0x00, 0x04, // cmdOffset = 4
            0x00, 0x00, // date = 0
            0x00, 0x04, // next_cmd_pos = 4 (last DCSQ)
            0x02,       // STP_DSP
            0xFF,       // CMD_END
        ])
    }
}
