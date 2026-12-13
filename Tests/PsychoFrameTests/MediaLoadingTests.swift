import AVFoundation
import Foundation
@testable import PsychoFrame
import ReelCore
import ReelEngine
import Testing

// Limit simultaneous high-bitrate generators during the timing-sensitive playback suites.
@Suite(.serialized) struct MediaLoadingTests {
    @Test @MainActor func mkvFlagsAndExplicitHostControl() async throws {
        let files = try Fixtures()
        defer { withExtendedLifetime(files) {} }
        try files.write("cue.srt", "1\n00:00:00,000 --> 00:00:00,900\nOpening\n")
        let url = try await files.make("flags.mkv", [
            "-f", "lavfi", "-i", "testsrc2=s=160x96:d=1:r=25",
            "-f", "lavfi", "-i", "sine=f=320:d=1", "-i", "cue.srt",
            "-map", "0:v", "-map", "1:a", "-map", "1:a", "-map", "2:s", "-map", "2:s",
            "-c:v", "ffv1", "-c:a", "pcm_s16le", "-c:s", "srt",
            "-metadata:s:a:1", "language=jpn", "-metadata:s:s:1", "title=Dialogue",
            "-disposition:a:0", "forced", "-disposition:a:1", "default",
            "-disposition:s:0", "forced", "-disposition:s:1", "default"
        ])
        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.audioTracks.map(\.isForced) == [true, false])
        #expect(probe.audioTracks.map(\.isDefault) == [false, true])
        #expect(probe.audioTracks.last?.languageCode == "jpn")
        #expect(probe.subtitleTracks.map(\.isForced) == [true, false])
        #expect(probe.subtitleTracks.map(\.isDefault) == [false, true])
        #expect(probe.subtitleTracks.last?.title == "Dialogue")
        #expect(PsychoFrameConfiguration.default.embeddedSubtitlePolicy == .off)
        let policies: [(EmbeddedSubtitlePolicy, Int?)] = [(.off, nil), (.respectDefaultFlags, 4), (.forcedOnly, 3)]
        for (policy, expected) in policies {
            let player = PsychoFrameController(configuration: .init(audioOutputEnabled: false, embeddedSubtitlePolicy: policy))
            let info = try await player.load(.file(url))
            #expect(info.audioTracks == probe.audioTracks)
            #expect(info.subtitleTracks == probe.subtitleTracks)
            #expect(player.tracks?.selectedAudio == 2)
            #expect(player.selectedSubtitleTrackID == expected)
            #expect((await player.currentSubtitleBitmap() != nil) == (expected != nil))
            if policy == .off {
                #expect(await player.subtitleDiagnostics() == nil)
                try await player.selectSubtitleTrack(4)
                #expect(await player.currentSubtitleBitmap() != nil)
                try await player.load(.file(url))
                #expect(player.selectedSubtitleTrackID == nil)
                #expect(await player.currentSubtitleBitmap() == nil)
            }
            await player.setSubtitleVisibility(embedded: false, liveOverride: true)
            #expect(await player.currentSubtitleBitmap() == nil)
            await player.close()
        }

        try await files.run("mkvpropedit", ["flags.mkv", "--edit", "track:a2", "--set", "flag-default=0",
                                              "--edit", "track:s2", "--set", "flag-default=0"])
        let player = PsychoFrameController(configuration: .init(audioOutputEnabled: false, embeddedSubtitlePolicy: .respectDefaultFlags))
        try await player.load(.file(url))
        #expect(player.tracks?.selectedAudio == 1)
        #expect(player.selectedSubtitleTrackID == 3)
        #expect(await player.currentSubtitleBitmap() != nil)
        await player.close()
        try await files.run("mkvpropedit", ["flags.mkv", "--edit", "track:s1", "--set", "flag-forced=0"])
        try await player.load(.file(url))
        #expect(player.selectedSubtitleTrackID == nil)
        #expect(await player.currentSubtitleBitmap() == nil)
        await player.close()
        try await files.run("mkvpropedit", ["flags.mkv", "--edit", "track:s2", "--set", "flag-default=1"])
        let forced = PsychoFrameController(configuration: .init(audioOutputEnabled: false, embeddedSubtitlePolicy: .forcedOnly))
        try await forced.load(.file(url))
        #expect(forced.selectedSubtitleTrackID == nil)
        #expect(await forced.currentSubtitleBitmap() == nil)
        await forced.close()
    }

    @Test @MainActor func fastDVDPlaybackFromFolderAndUDFImage() async throws {
        let dvd = try await SyntheticDVDFixture()
        let files = try Fixtures()
        defer { withExtendedLifetime((dvd, files)) {} }
        let image = files.directory.appending(path: "Anime.iso")
        // hdiutil does not guarantee adjacent extents for split VOB files. Make
        // the image title contiguous while keeping the folder test multi-VOB.
        let root = files.directory.appending(path: "Disc", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: dvd.discRootURL, to: root)
        let first = root.appending(path: "VIDEO_TS/VTS_01_1.VOB")
        let second = root.appending(path: "VIDEO_TS/VTS_01_2.VOB")
        try (Data(contentsOf: first) + Data(contentsOf: second)).write(to: first)
        try FileManager.default.removeItem(at: second)
        try await files.run("hdiutil", ["makehybrid", "-quiet", "-udf", "-udf-version", "1.02",
                                         "-o", image.path, root.path])
        let player = PsychoFrameController(configuration: .init(
            enabledCapabilities: [.videoTSCatalog, .frameTap, .offClockFrameCapture], decoderPolicy: .forceSoftwareRaw,
            audioOutputEnabled: false, embeddedSubtitlePolicy: .respectDefaultFlags
        ))
        for url in [dvd.discRootURL, image] {
            let catalog = try await PsychoFrameTools.catalogDVD(at: url)
            #expect(catalog.rootURL == url.standardizedFileURL)
            #expect(catalog.titles.count == 4)
            let longest = try #require(catalog.mainTitle)
            #expect(!longest.isStub)
            #expect(catalog.titles.allSatisfy { $0.isStub || $0.duration.rawPTS <= longest.duration.rawPTS })
            let reversed = DVDCatalog(rootURL: catalog.rootURL, videoTSURL: catalog.videoTSURL,
                                      volumeIdentifier: nil, discID: nil, dvdCSSAvailable: false,
                                      titles: catalog.titles.reversed())
            #expect(reversed.titles.first?.isStub == true)
            #expect(reversed.mainTitle?.duration == longest.duration)
            let source = MediaSource.dvdTitle(folderURL: catalog.rootURL, titleIndex: 1)
            let target = try await source.playbackTarget(catalog: nil, dvdCSSLibraryPath: nil)
            #expect(target.inputFormat?.options["preindex"] == "0")
            let start = ContinuousClock.now
            let info = try await player.load(source, dvdCatalog: catalog)
            #expect(ContinuousClock.now - start < .seconds(3))
            #expect(info.formatName == "dvdvideo")
            #expect(player.packetIndex == nil)
            let subtitle = try #require(info.subtitleTracks.first)
            try await player.selectSubtitleTrack(subtitle.streamIndex)
            try await player.seek(CMTime(value: 350, timescale: 1_000))
            #expect(await player.currentSubtitleBitmap() != nil)
            try await player.seek(CMTime(seconds: 2, preferredTimescale: 1_000))
            let frame = try #require(await player.currentFrameSnapshot())
            #expect(frame.pts.milliseconds >= 1_500)
            if url == image {
                let plain = try await player.captureFrame(atMs: 350)
                let captioned = try await player.captureFrame(atMs: 350, includeSubtitles: true)
                let before = try #require(plain.dataProvider?.data)
                let after = try #require(captioned.dataProvider?.data)
                #expect(!CFEqual(before, after))
                #expect(player.clock.currentTime.seconds >= 1.5)
            }
            await player.close()
        }
    }

    @Test func rejectsInvalidISOWithoutScanningMedia() async throws {
        let files = try Fixtures()
        defer { withExtendedLifetime(files) {} }
        let url = try files.write("not-a-disc.ISO", "Invalid DVD")
        let folder = files.directory.appending(path: "Data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try files.write("Data/readme.txt", "Data disc")
        let image = files.directory.appending(path: "data.iso")
        try await files.run("hdiutil", ["makehybrid", "-quiet", "-udf", "-udf-version", "1.02",
                                         "-o", image.path, folder.path])
        for invalid in [url, image] {
            let start = ContinuousClock.now
            await #expect {
                try await PsychoFrameTools.catalogDVD(at: invalid)
            } throws: { error in
                if case PsychoFrameError.invalidDVDFolder = error { return true }
                return false
            }
            #expect(ContinuousClock.now - start < .seconds(1))
        }
    }
}
