import Foundation
@testable import PsychoFrame
import ReelEngine
import Testing

struct BDMVRemuxReportTests {
    @Test func originalExportSignature() {
        let export: (URL, Int, Int, ClosedRange<Int>?, URL, (@Sendable (Double) -> Void)?) async throws -> Void
            = PsychoFrameTools.exportBDMVPlaylistLossless
        _ = export
    }

    @Test func inspectionIsReadOnlyAndExplainsMissingTracks() async throws {
        let fixture = try await SyntheticBDMVFixture()
        func snapshot() throws -> [String: Data] {
            let root = fixture.rootDirectory
            let files = try FileManager.default.subpathsOfDirectory(atPath: root.path(percentEncoded: false))
            return try Dictionary(uniqueKeysWithValues: files.map { name in
                let url = root.appending(path: name)
                let directory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                return (name, directory ? Data() : try Data(contentsOf: url))
            })
        }
        let before = try snapshot()
        let plan = try await PsychoFrameTools.inspectBDMVPlaylistRemux(from: fixture.discRootURL, playlistID: 1)
        #expect(try snapshot() == before)
        #expect(plan.playlistID == 1)
        #expect(plan.angle == 1)
        #expect(plan.chapterRange == nil)
        #expect(plan.plannedTimeRange.start.rawPTS == 0)
        #expect(plan.plannedTimeRange.end.rawPTS == 540_000)
        #expect(plan.chapters.map(\.startTime.rawPTS) == [0, 135_000, 270_000, 405_000])
        #expect(plan.includedStreams.map(\.outputCodec) == ["h264", "pcm_s24be", "ac3"])
        #expect(plan.omittedStreams.contains { $0.stream.codec == "hdmv_pgs_subtitle" && $0.reason == .missingFromTransport })
        #expect(plan.sharedPIDAudioStatus == .notDetected)
        #expect(plan.dolbyVisionELStatus == .notDetected)
        #expect(plan.estimatedOutputBytes > 6 * 48_000 * 3)
    }

    @Test func sharedPIDRequiresMatchingCompanion() {
        let hd = BDMVRemuxStream(pid: 0x1100, sourceIndex: 1, codec: "truehd", outputCodec: "truehd")
        let core = BDMVRemuxStream(pid: 0x1100, sourceIndex: 2, codec: "ac3", outputCodec: "ac3")
        let omitted = BDMVRemuxStream(pid: 0x1100, sourceIndex: 2, codec: "ac3", outputCodec: nil)
        let other = BDMVRemuxStream(pid: 0x1101, sourceIndex: 3, codec: "ac3", outputCodec: "ac3")
        #expect(BDMVPlaylistExporter.audioStatus([hd, other]) == .coreNotExposed)
        #expect(BDMVPlaylistExporter.audioStatus([hd, core]) == .bothIncluded)
        #expect(BDMVPlaylistExporter.audioStatus([hd, omitted]) == .partiallyOmitted)
    }

    @Test func reportMatchesPacketsAndRetainsLeadInAcrossSplice() async throws {
        let fixture = try await SyntheticBDMVFixture()
        let url = fixture.playlistURL(1)
        var bytes = [UInt8](try Data(contentsOf: url))
        let marks = Int(try BDMVBytes(bytes, name: "playlist").u32(12))
        // Move mark 2 to 1.6 seconds, 100 ms past the 1.5 second IDR.
        let position = marks + 6 + 14 + 4
        bytes.replaceSubrange(position..<(position + 4), with: withUnsafeBytes(of: UInt32(162_000).bigEndian) { Array($0) })
        try Data(bytes).write(to: url)
        let plan = try await PsychoFrameTools.inspectBDMVPlaylistRemux(
            from: fixture.discRootURL, playlistID: 1, chapterRange: 2...3
        )
        let output = fixture.rootDirectory.appending(path: "slice.mkv")
        let report = try await PsychoFrameTools.exportBDMVPlaylistLosslessWithReport(
            from: fixture.discRootURL, playlistID: 1, chapterRange: 2...3, to: output
        )
        #expect(report.plan == plan)
        #expect(report.requestedTimeRange.start.rawPTS == 144_000)
        #expect(report.requestedTimeRange.end.rawPTS == 405_000)
        #expect(report.actualTimeRange.start.rawPTS == 135_000)
        #expect(report.actualTimeRange.end.rawPTS == 405_000)
        #expect(report.appliedKeyframeLeadIn.rawPTS == 9_000)
        #expect(report.timestampCorrections.origin.rawPTS == 135_000)
        #expect(report.timestampCorrections.playItemOffsets == [0: -180_000, 1: -630_000])
        #expect(report.chapters.map(\.sourceIndex) == [2, 3])
        #expect(report.chapters.map(\.startTime.rawPTS) == [0, 135_000])
        #expect(report.chapters.map(\.endTime.rawPTS) == [135_000, 270_000])
        let probe = try await PsychoFrameTools.probe(.file(output))
        #expect(probe.chapters.map(\.start.milliseconds) == [0, 1_500])
        let size = try Data(contentsOf: output).count
        #expect(report.actualOutputBytes == UInt64(size))
        #expect(abs(Double(report.estimatedOutputBytes) / Double(report.actualOutputBytes) - 1) < 0.1)
        let reader = try ReelEngine.MediaSource(url: output, trackLog: false)
        var packets = [UInt64](repeating: 0, count: reader.streamCount)
        while let packet = try reader.readPacket() { packets[packet.streamIndex] += 1 }
        #expect(packets.first == 72)
        #expect(report.streamStats.map(\.packetCount) == packets)
        #expect(report.streamStats.first { $0.stream.codec == "pcm_bluray" }?.byteCount == 3 * 48_000 * 3)
        #expect(report.streamStats.allSatisfy { $0.byteCount > 0 })
        #expect(report.provenance.precision.outputFormat == "Matroska")
    }
}
