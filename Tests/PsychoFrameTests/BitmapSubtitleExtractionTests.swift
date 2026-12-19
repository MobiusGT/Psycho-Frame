import CReelDeps
import Foundation
@testable import PsychoFrame
import ReelEngine
import Testing

struct BitmapSubtitleExtractionTests {
    private struct SUP {
        var data = Data()

        mutating func segment(_ type: UInt8, _ pts: UInt32, _ payload: [UInt8]) {
            data.append(contentsOf: [0x50, 0x47])
            withUnsafeBytes(of: pts.bigEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: [0, 0, 0, 0, type])
            withUnsafeBytes(of: UInt16(payload.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: payload)
        }

        mutating func display(_ pts: UInt32, number: UInt8, forced: Bool?, oversized: Bool = false, largeObject: Bool = false) {
            var pcs: [UInt8] = [oversized ? 0x10 : 0x07, 0x80, 4, 0x38, 0x10, 0, number, 0x80, 0, 0, 0]
            if let forced {
                pcs[10] = 1
                pcs += [0, 0, 0, forced ? 0x40 : 0, 0, 50, 0, 60]
            }
            segment(0x16, pts, pcs)
            if forced != nil {
                segment(0x17, pts, [1, 0, 0, 50, 0, 60, 0, 4, 0, 2])
                segment(0x14, pts, [0, 0, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255])
                let row: [UInt8] = [1, 1, 1, 1, 0, 0]
                let header: [UInt8] = [0, 0, 0, 0xc0, 0, 0, 16, largeObject ? 0x10 : 0, 4, 0, 2]
                segment(0x15, pts, header + row + row)
            }
            segment(0x80, pts, [])
        }
    }

    private func fixture(oversized: Bool = false, largeObject: Bool = false) throws -> URL {
        var sup = SUP()
        sup.display(90_001, number: 0, forced: true, oversized: oversized, largeObject: largeObject)
        sup.display(180_007, number: 1, forced: nil)
        sup.display(270_011, number: 2, forced: false)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sup")
        try sup.data.write(to: url)
        return url
    }

    @Test func standalonePGSRetainsCompositionAndClearClock() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = try await PsychoFrameTools.probe(.file(url))
        #expect(probe.formatName == "sup")
        #expect(probe.codedSize == nil)
        #expect(probe.audioTracks.isEmpty)
        #expect(probe.subtitleTracks.count == 1)
        let result = try await PsychoFrameTools.extractAllBitmapSubtitles(.init(source: .file(url), streamIndex: 0))
        try #require(result.cueCount == 2)
        #expect(result.objectCount == 2)
        #expect(result.forcedCueCount == 1)
        #expect(result.forcedObjectCount == 1)
        #expect(result.dvdCLUTProvenance == nil)
        let first = result.cues[0]
        let second = result.cues[1]
        let ticks = Rational(1, 90_000)
        #expect(first.startTime == RationalTime(rawPTS: 90_001, timebase: ticks))
        #expect(first.endTime == RationalTime(rawPTS: 180_007, timebase: ticks))
        #expect(second.startTime == RationalTime(rawPTS: 270_011, timebase: ticks))
        #expect(second.endTime == nil)
        #expect(first.hasForcedObjects && first.isFullyForced)
        #expect(!second.hasForcedObjects && !second.isFullyForced)
        #expect(second.objects.first?.isForced == false)
        #expect(first.canvasSize == VideoSize(width: 1_920, height: 1_080))
        let object = try #require(first.objects.first)
        #expect(object.isForced)
        #expect(object.placementRect == CGRect(x: 50, y: 60, width: 4, height: 2))
        #expect(object.bytesPerRow == 16)
        #expect(object.rgba == Data(repeating: 255, count: 32))
    }

    @Test func dvdPaletteAndForcedStopCommands() throws {
        let palette = Array(repeating: "ff8800", count: 16).joined(separator: ", ")
        let container = DVDPalette.parse(Data("palette: \(palette)\n".utf8), fromIFO: false)
        #expect(container.provenance == .containerMetadata)
        #expect(container.rgba == Array(repeating: 0xff8800ff, count: 16))
        let ifo = DVDPalette.parse(Data(Array(repeating: [UInt8(0), 235, 128, 128], count: 16).joined()), fromIFO: true)
        #expect(ifo.provenance == .ifoPalette)
        #expect(ifo.rgba == Array(repeating: 0xffffffff, count: 16))
        #expect(DVDPalette.parse(Data(), fromIFO: true).provenance == .defaultFallback)

        // Two fields, each one run of four pixels. DCSQ at 6, stop sequence at 30.
        let spu: [UInt8] = [
            0, 36, 0, 6, 0x11, 0x11, 0, 0, 0, 30,
            0, 3, 0x32, 0x10, 4, 0xff, 0xf0, 5, 0, 0xa0, 13, 1, 0x40, 21,
            6, 0, 4, 0, 5, 0xff, 0, 90, 0, 30, 2, 0xff
        ]
        var parameters = AVCodecParameters()
        parameters.codec_type = AVMEDIA_TYPE_SUBTITLE
        parameters.codec_id = AV_CODEC_ID_DVD_SUBTITLE
        parameters.width = 720
        parameters.height = 480
        let decoder = try ReelEngine.SubtitleDecoder(parameters: &parameters, streamIndex: 0, timeBase: Rational(1, 90_000))
        let cue = try #require(try decoder.extractDisplay(spu, pts: 9_001, dvd: true, videoCanvas: nil, palette: nil))
        #expect(cue.objects.first?.isForced == true)
        #expect(cue.startTime.rawPTS == 9_001)
        #expect(cue.endTime?.rawPTS == 101_161)
        #expect(cue.canvasSize == VideoSize(width: 720, height: 480))
    }

    @Test(arguments: [true, false]) func rejectsOversizedHeaders(canvas: Bool) async throws {
        let url = try fixture(oversized: canvas, largeObject: !canvas)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: BitmapSubtitleError.allocationLimitExceeded) {
            try await PsychoFrameTools.extractAllBitmapSubtitles(.init(source: .file(url)))
        }
    }

    @Test func collectionBudgetAndMidStreamCancellation() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: BitmapSubtitleError.collectionLimitExceeded) {
            try await PsychoFrameTools.extractAllBitmapSubtitles(.init(source: .file(url), maximumBytes: 32))
        }
        let task = Task {
            var iterator = PsychoFrameTools.extractBitmapSubtitles(.init(source: .file(url))).makeAsyncIterator()
            let first = try await iterator.next()
            try #require(first != nil)
            withUnsafeCurrentTask { $0?.cancel() }
            let second = try await iterator.next()
            #expect(second == nil)
            try Task.checkCancellation()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
