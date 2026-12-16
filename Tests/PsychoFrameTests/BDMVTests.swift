import CoreMedia
import CReelDeps
import Foundation
import os
@testable import PsychoFrame
import ReelCore
@testable import ReelEngine
import Testing

@Suite(.serialized) struct BDMVTests {
    // MARK: Parsing and resolution

    @Test func malformedRecordsCannotBorrowBytesFromTheNextRecord() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let data = BDMVBytes([UInt8](try Data(contentsOf: fixture.playlistURL(1))), name: "00001.mpls")
        let list = Int(try data.u32(8))
        let marks = Int(try data.u32(12))
        let item = list + 10
        let stn = item + 2 + 32
        let entry = stn + 2 + 14
        let attributes = entry + 1 + (try data.u8(entry))
        let second = item + 2 + (try data.u16(item))
        #expect(throws: PsychoFrameError.self) { try data.require(Int.max, 1) }
        for count in [15, 39, item + 1, marks - 1, data.count - 1] {
            #expect(throws: PsychoFrameError.self) {
                try MPLSParser.parse(BDMVBytes(Array(data.bytes.prefix(count)), name: data.name))
            }
        }
        let mutations: [(Int, UInt8)] = [
            (8, 255), (list + 3, 0), (item + 1, 0), (second + 1, 31), (item + 2 + 12, 255),
            (item + 2 + 10, 0x11), (stn + 1, 13), (stn + 1, 255), (entry, 2), (entry, 255),
            (attributes, 0), (attributes, 255), (marks + 3, 2)
        ]
        for (offset, value) in mutations {
            var bytes = data.bytes
            bytes[offset] = value
            #expect(throws: PsychoFrameError.self, "Offset \(offset), value \(value)") {
                try MPLSParser.parse(BDMVBytes(bytes, name: data.name))
            }
        }
        var bytes = data.bytes
        bytes[marks + 8] = 255
        #expect(try MPLSParser.parse(BDMVBytes(bytes, name: data.name)).marks.count == 3)
        let clpi = fixture.bdmvURL.appending(path: "CLIPINF/00001.clpi")
        var clip = [UInt8](try Data(contentsOf: clpi))
        let sequence = Int(try BDMVBytes(clip, name: "clip").u32(8))
        #expect(CLPIParser.firstPresentationTime(BDMVBytes(clip, name: "clip")) == 180_000)
        clip[sequence + 3] = 21
        #expect(CLPIParser.firstPresentationTime(BDMVBytes(clip, name: "clip")) == nil)
    }

    @Test func catalogParsesPlayItemsAnglesSTNChaptersAndFilters() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let catalog = try await PsychoFrameTools.catalogBDMV(at: fixture.discRootURL)

        // 00002 is a 1 s stub and 00003 duplicates 00001.
        #expect(catalog.playlists.map(\.playlistID) == [1, 4])
        #expect(catalog.mainPlaylist?.playlistID == 1)
        #expect(catalog.bdmvURL.lastPathComponent == "BDMV")

        let main = try #require(catalog.playlist(1))
        #expect(main.duration.rawPTS == SyntheticBDMVFixture.playlistTicks)
        #expect(main.angleCount == 1)
        #expect(main.playItems.map(\.clipID) == ["00001", "00002"])
        #expect(main.playItems.map(\.inTime) == [90_000, 450_000])
        #expect(main.playItems.map(\.outTime) == [225_000, 585_000])
        #expect(main.playItems.map(\.startTime.rawPTS) == [0, 270_000])
        #expect(main.playItems.allSatisfy { $0.connectionCondition == 1 && !$0.isMultiAngle && $0.clipURL != nil })
        #expect(main.chapters.map(\.startTime.rawPTS) == SyntheticBDMVFixture.chapterStarts)
        #expect(main.chapters.map(\.duration.rawPTS) == [135_000, 135_000, 135_000, 135_000])
        #expect(main.chapters.map(\.playItemIndex) == [0, 0, 1, 1])

        let video = try #require(main.videoTracks.first)
        #expect(video.pid == SyntheticBDMVFixture.videoPID)
        #expect(video.codec == "h264")
        #expect(video.format == "1080p")
        #expect(video.frameRate == "23.976")
        #expect(main.audioTracks.map(\.pid) == [SyntheticBDMVFixture.lpcmPID, SyntheticBDMVFixture.ac3PID])
        #expect(main.audioTracks.map(\.codec) == ["pcm_bluray", "ac3"])
        #expect(main.audioTracks.map(\.languageCode) == ["eng", "jpn"])
        #expect(main.audioTracks.allSatisfy { $0.sampleRate == 48_000 })
        #expect(main.audioTracks.map(\.format) == ["mono", "stereo"])
        #expect(main.subtitleTracks.map(\.codec) == ["hdmv_pgs_subtitle"])
        #expect(main.subtitleTracks.map(\.languageCode) == ["fra"])

        let angles = try #require(catalog.playlist(4))
        #expect(angles.angleCount == 2)
        #expect(angles.playItems[0].isMultiAngle)
        #expect(angles.playItems[0].angleClipIDs == ["00001", "00003"])
        #expect(angles.playItems[0].angleClipURLs.allSatisfy { $0 != nil })

        // The BDMV folder and a .mpls file reach the same catalog.
        let viaFolder = try await PsychoFrameTools.catalogBDMV(at: fixture.bdmvURL)
        let viaPlaylist = try await PsychoFrameTools.catalogBDMV(at: fixture.playlistURL(4))
        #expect(viaFolder.playlists == catalog.playlists)
        #expect(viaPlaylist.playlists == catalog.playlists)
    }

    @Test func resolverSelectsMainOrNamedPlaylistAndKeepsM2TSAsFile() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let disc = try await DVDFolderResolver.resolve([fixture.discRootURL])
        guard case .bdmvPlaylist(_, let main, let angle) = disc.source else {
            Issue.record("Expected a Blu-ray playlist, got \(disc.source)")
            return
        }
        #expect(main == 1)
        #expect(angle == 1)
        #expect(disc.bdmvCatalog?.playlists.count == 2)
        #expect(disc.catalog == nil)

        // A stub left out of the catalog still opens when its .mpls is chosen.
        let stub = try await DVDFolderResolver.resolve([fixture.playlistURL(2)])
        guard case .bdmvPlaylist(_, let stubID, _) = stub.source else {
            Issue.record("Expected the stub playlist")
            return
        }
        #expect(stubID == 2)
        #expect(stub.bdmvCatalog?.playlist(stubID)?.chapters.count == 1)
        #expect(disc.bdmvCatalog?.playlist(stubID) == nil)

        let second = try disc.selectingPlaylist(4, angle: 2)
        guard case .bdmvPlaylist(_, 4, 2) = second.source else {
            Issue.record("Expected playlist 4 angle 2")
            return
        }
        #expect(throws: PsychoFrameError.bdmvAngleOutOfRange(requested: 3, available: 2)) {
            try disc.selectingPlaylist(4, angle: 3)
        }
        #expect(throws: PsychoFrameError.bdmvPlaylistNotFound(2)) {
            try disc.selectingPlaylist(2)
        }

        let clip = try await DVDFolderResolver.resolve([fixture.clipURL("00001")])
        guard case .file = clip.source else {
            Issue.record("A standalone .m2ts must stay a plain file")
            return
        }
    }

    @Test func lowercaseFoldersAndUppercaseExtensionsResolve() async throws {
        let fixture = try await SyntheticBDMVFixture(lowercase: true)
        #expect(fixture.bdmvURL.lastPathComponent == "bdmv")
        let catalog = try await PsychoFrameTools.catalogBDMV(at: fixture.discRootURL)
        #expect(catalog.playlists.map(\.playlistID) == [1, 4])
        #expect(catalog.playlist(1)?.playItems.allSatisfy { $0.clipURL?.pathExtension == "M2TS" } == true)
        let probe = try await PsychoFrameTools.probe(.bdmvPlaylist(folderURL: fixture.playlistURL(1), playlistID: 1))
        #expect(abs((probe.duration?.cmTime.seconds ?? 0) - 6.0) < 0.05)
    }

    @Test func scrambledClipThrowsEncryptedBDMV() async throws {
        let fixture = try await SyntheticBDMVFixture()
        try fixture.scrambleFirstClip()
        await #expect(throws: PsychoFrameError.encryptedBDMV("00001.m2ts")) {
            try await PsychoFrameTools.catalogBDMV(at: fixture.discRootURL)
        }
        await #expect(throws: PsychoFrameError.encryptedBDMV("00001.m2ts")) {
            try await PsychoFrameTools.probe(.bdmvPlaylist(folderURL: fixture.discRootURL, playlistID: 1))
        }
        let decrypted = try await SyntheticBDMVFixture()
        #expect(throws: Never.self) { try FolderBDMVSourceProvider().verifyDecrypted(decrypted.clipURL("00002")) }
    }

    // MARK: Playback

    @Test func splicerHonorsAbortEvenWithBufferedDataAndResetsOnRewind() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let interrupt = ReadInterrupt()
        let source = MediaSource.bdmvPlaylist(folderURL: fixture.discRootURL, playlistID: 1)
        let reader = try source.openEngineReader(interrupt: interrupt)
        let first = try #require(try reader.readPacket())
        var last: [Int: Int64] = [:]
        while let packet = try reader.readPacket() {
            guard let dts = packet.rawDTS else { continue }
            if let previous = last[packet.streamIndex] { #expect(dts > previous) }
            last[packet.streamIndex] = dts
        }
        #expect(last.count == 3)
        try reader.rewind()
        #expect(try reader.readPacket()?.rawPTS == first.rawPTS)
        interrupt.abort()
        #expect(throws: FFmpegError.self) { try reader.readPacket() }
        #expect(throws: FFmpegError.self) { try reader.rewind() }
    }

    @Test func probeSplicesPlayItemsWithSTNLanguagesAndChapters() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let source = MediaSource.bdmvPlaylist(folderURL: fixture.discRootURL, playlistID: 1)
        let probe = try await PsychoFrameTools.probe(source)
        #expect(probe.formatName == "mpegts")
        #expect(abs((probe.duration?.cmTime.seconds ?? 0) - 6.0) < 0.05)
        #expect(probe.chapters.map { Int64(($0.start.cmTime.seconds * 90_000).rounded()) } == SyntheticBDMVFixture.chapterStarts)
        #expect(probe.audioTracks.map(\.languageCode) == ["eng", "jpn"])
        #expect(probe.audioTracks.map(\.codec) == ["pcm_bluray", "ac3"])

        let index = try await VideoPacketIndexer.index(source)
        #expect(index.count == 144)
        let stamps = index.entries.map(\.pts)
        #expect(zip(stamps, stamps.dropFirst()).allSatisfy { $0 < $1 })
        #expect(stamps.first == 0)
        #expect(stamps.last == 536_250)
        // The second PlayItem's IDR lands exactly at the splice.
        #expect(index.entries.contains { $0.pts == 270_000 && $0.isKeyframe })
        #expect(index.keyframeIndices.count >= 12)
    }

    @Test @MainActor func twoPlayItemPlaybackSeeksAndStepsAcrossTheSplice() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let source = MediaSource.bdmvPlaylist(folderURL: fixture.discRootURL, playlistID: 1)

        let disabled = PsychoFrameController(configuration: .init(audioOutputEnabled: false))
        await #expect(throws: TimelineError.disabled(.bdmvCatalog)) {
            try await disabled.load(source)
        }

        let controller = PsychoFrameController(configuration: PsychoFrameConfiguration(
            enabledCapabilities: [.bdmv, .packetIndex, .gopRingBuffer, .zeroCopyYCbCrFrameTap, .headlessLumaFrameChecksum],
            audioOutputEnabled: false
        ))
        let selection = try await DVDFolderResolver.resolve([fixture.discRootURL])
        let info = try await controller.load(selection)
        #expect(info.formatName == "mpegts")
        #expect(abs((info.duration?.seconds ?? 0) - 6.0) < 0.05)
        #expect(info.audioTracks.map(\.languageCode) == ["eng", "jpn"])
        #expect(controller.bdmvCatalog?.mainPlaylist?.playlistID == 1)
        let index = try #require(await controller.waitForPacketIndex())
        #expect(index.count == 144)

        // Seek across the PlayItem boundary in both directions.
        try await controller.seek(CMTime(value: 4_250, timescale: 1_000))
        let late = try #require(await controller.currentFrameSnapshot())
        #expect(abs(late.pts.cmTime.seconds - 4.25) < 0.001)
        try await controller.seek(CMTime(value: 1_000, timescale: 1_000))
        let early = try #require(await controller.currentFrameSnapshot())
        #expect(abs(early.pts.cmTime.seconds - 1.0) < 0.001)

        // Step frame by frame through the splice (2.875 s, ..., 3.0 s from 00002.m2ts) and back.
        try await controller.seek(CMTime(value: 2_875, timescale: 1_000))
        var previous = try #require(await controller.currentFrameSnapshot()).pts.cmTime.seconds
        #expect(abs(previous - 2.875) < 0.001)
        for _ in 0..<4 {
            let stepped = try #require(try await controller.stepFrame(by: 1)).pts.cmTime.seconds
            #expect(abs(stepped - previous - 1.0 / 24) < 0.001)
            previous = stepped
        }
        #expect(abs(previous - 3.0417) < 0.001)
        for _ in 0..<3 {
            let stepped = try #require(try await controller.stepFrame(by: -1)).pts.cmTime.seconds
            #expect(abs(previous - stepped - 1.0 / 24) < 0.001)
            previous = stepped
        }
        #expect(abs(previous - 2.9167) < 0.001)

        // Angle 2 of playlist 00004 shows clip 00003 on the same timeline.
        let angleOne = try #require(await controller.currentFrameSnapshot()).lumaChecksum()
        let angleTwo = try selection.selectingPlaylist(4, angle: 2)
        let angleInfo = try await controller.load(angleTwo)
        #expect(abs((angleInfo.duration?.seconds ?? 0) - 6.0) < 0.05)
        try await controller.seek(CMTime(value: 2_917, timescale: 1_000))
        let other = try #require(await controller.currentFrameSnapshot())
        #expect(abs(other.pts.cmTime.seconds - 2.9167) < 0.001)
        #expect(other.lumaChecksum() != angleOne)
        await controller.close()
        #expect(controller.bdmvCatalog == nil)
    }

    // MARK: Lossless export

    @Test func wholeExportKeepsVideoBeforeTheFirstEntryMark() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let url = fixture.playlistURL(1)
        var bytes = [UInt8](try Data(contentsOf: url))
        let marks = Int(try BDMVBytes(bytes, name: "playlist").u32(12))
        bytes[marks + 7] = 2 // The first mark is a link, leaving the first chapter at 1.5 s.
        try Data(bytes).write(to: url)
        let full = fixture.rootDirectory.appending(path: "full.mkv")
        try await PsychoFrameTools.exportBDMVPlaylistLossless(from: fixture.discRootURL, playlistID: 1, to: full)
        #expect(try Self.packetSummary(full).videoPackets == 144)
        let probe = try await PsychoFrameTools.probe(.file(full))
        #expect(probe.chapters.first?.start.milliseconds == 1_500)
    }

    @Test func missingSecondClipDuringExportLeavesNoPartialFile() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let clip = fixture.clipURL("00002")
        let folder = fixture.rootDirectory.appending(path: "failure", directoryHint: .isDirectory)
        await #expect(throws: EngineError.self) {
            try await PsychoFrameTools.exportBDMVPlaylistLossless(
                from: fixture.discRootURL, playlistID: 1, to: folder.appending(path: "failed.mkv")
            ) { progress in
                if progress == 0 { try? FileManager.default.removeItem(at: clip) }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).isEmpty)
    }

    @Test func pgsKeepsCompleteSetsAndUsesThePresentationTimestamp() throws {
        var merger = BDMVPlaylistExporter.PGSAssembler()
        let pcs: [UInt8] = [0x16, 0, 11] + Array(repeating: 0, count: 11)
        let end: [UInt8] = [0x80, 0, 0]
        #expect(try merger.append(end, pts: 1, dts: 1, position: 0).isEmpty)
        #expect(try merger.append(pcs, pts: 2, dts: 1, position: 1).isEmpty)
        let completed = try merger.append(end, pts: nil, dts: 0, position: -1)
        #expect(completed.first?.bytes == pcs + end)
        #expect(completed.first?.pts == 2)
        let pair = try merger.append(pcs + end + pcs + end, pts: 3, dts: 2, position: 2)
        #expect(pair.count == 2)
        _ = try merger.append(pcs, pts: 4, dts: 3, position: 3)
        #expect(try merger.append(end, pts: 5, dts: 4, position: 1 << 40).isEmpty)
        #expect(throws: ClipExportError.self) { try merger.append([0x80, 0, 2], pts: 6, dts: 5, position: 4) }
    }

    @Test func lpcmRejectsTruncatedFramesAndDepthChanges() {
        func repack(_ payload: [UInt8], width: Int) -> [UInt8]? {
            var bytes = payload
            return bytes.withUnsafeMutableBufferPointer { buffer in
                var packet = AVPacket()
                packet.data = buffer.baseAddress
                packet.size = Int32(buffer.count)
                return BDMVPlaylistExporter.Remuxer.repackLPCM(&packet, bytesPerSample: width, channels: 6)
            }
        }
        let frame: [UInt8] = [0, 12, 0x91, 0x40, 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6]
        #expect(repack(frame, width: 2) == [0, 1, 0, 2, 0, 3, 0, 6, 0, 4, 0, 5])
        #expect(repack(Array(frame.dropLast()), width: 2) == nil)
        #expect(repack(frame, width: 3) == nil)
    }

    @Test func losslessExportWritesMatroskaWithTracksChaptersAndMonotonicTimestamps() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let folder = fixture.rootDirectory.appending(path: "export", directoryHint: .isDirectory)
        let full = folder.appending(path: "main.mkv")
        let reports = OSAllocatedUnfairLock<[Double]>(initialState: [])
        try await PsychoFrameTools.exportBDMVPlaylistLossless(
            from: fixture.discRootURL, playlistID: 1, to: full,
            progress: { value in reports.withLock { $0.append(value) } }
        )
        let progress = reports.withLock { $0 }
        #expect(progress.first == 0)
        #expect(progress.last == 1)
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 })

        let probe = try await PsychoFrameTools.probe(.file(full))
        #expect(probe.formatName.contains("matroska"))
        #expect(abs((probe.duration?.cmTime.seconds ?? 0) - 6.0) < 0.06)
        #expect(probe.chapters.map { ($0.start.cmTime.seconds * 10).rounded() / 10 } == [0, 1.5, 3.0, 4.5])
        #expect(probe.audioTracks.map(\.codec) == ["pcm_s24be", "ac3"])
        #expect(probe.audioTracks.map(\.languageCode) == ["eng", "jpn"])

        let summary = try Self.packetSummary(full)
        #expect(summary.videoPackets == 144)
        #expect(summary.monotonic)
        // 6 s of 24-bit mono at 48 kHz: the 4-byte headers and the pad channel are removed.
        #expect(summary.lpcmBytes == 6 * 48_000 * 3)

        let chapters = folder.appending(path: "chapters-2-3.mkv")
        try await PsychoFrameTools.exportBDMVPlaylistLossless(from: fixture.bdmvURL, playlistID: 1, chapterRange: 2...3, to: chapters)
        let part = try await PsychoFrameTools.probe(.file(chapters))
        #expect(abs((part.duration?.cmTime.seconds ?? 0) - 3.0) < 0.06)
        #expect(part.chapters.map { ($0.start.cmTime.seconds * 10).rounded() / 10 } == [0, 1.5])
        #expect(try Self.packetSummary(chapters).videoPackets == 72)

        await #expect(throws: PsychoFrameError.bdmvChapterRangeInvalid(requested: 3...5, available: 4)) {
            try await PsychoFrameTools.exportBDMVPlaylistLossless(
                from: fixture.discRootURL, playlistID: 1, chapterRange: 3...5, to: folder.appending(path: "bad.mkv")
            )
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        #expect(leftovers.sorted() == ["chapters-2-3.mkv", "main.mkv"])
    }

    @Test func cancelledExportRemovesThePartialFile() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let folder = fixture.rootDirectory.appending(path: "cancel", directoryHint: .isDirectory)
        let destination = folder.appending(path: "cancelled.mkv")
        let task = Task {
            try await PsychoFrameTools.exportBDMVPlaylistLossless(
                from: fixture.discRootURL, playlistID: 1, to: destination,
                // Progress runs on the exporting task: cancel it from inside, mid-copy.
                progress: { value in if value > 0, value < 1 { withUnsafeCurrentTask { $0?.cancel() } } }
            )
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        #expect(left.isEmpty)
    }

    private struct PacketSummary {
        var videoPackets = 0
        var lpcmBytes = 0
        var monotonic = true
    }

    private static func packetSummary(_ url: URL) throws -> PacketSummary {
        let reader = try ReelEngine.MediaSource(url: url, trackLog: false)
        var summary = PacketSummary()
        var last: [Int: Int64] = [:]
        while let packet = try reader.readPacket() {
            let index = packet.streamIndex
            if index == reader.videoStreamIndex { summary.videoPackets += 1 }
            if let stream = reader.stream(index), stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_PCM_S24BE {
                summary.lpcmBytes += packet.size
            }
            if let dts = packet.rawDTS {
                if let previous = last[index], dts <= previous { summary.monotonic = false }
                last[index] = dts
            }
        }
        return summary
    }
}
