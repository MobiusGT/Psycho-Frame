import Foundation
import ImageIO
import Testing
@testable import PsychoFrame

struct ContactSheetTests {
    @Test func coloredTilesAndStamps() async throws {
        let url = try SheetMovie.write([81, 145, 41, 235], chroma: [(90, 240), (54, 34), (240, 110), (128, 128)])
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = url.appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: destination) }
        let layout = ContactSheetLayout(columns: 2, rows: 2, tileWidth: 240, spacing: 4, margin: 6, headerHeight: 28)
        let request = ContactSheetRequest(source: .file(url), selection: .evenlySpaced(count: 4), layout: layout)
        let result = try await PsychoFrameTools.exportContactSheet(request, to: destination)
        #expect(try Data(contentsOf: destination) == result.pngData)
        #expect(result.pngData.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]))
        let imageSource = try #require(CGImageSourceCreateWithData(result.pngData as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        #expect(image.width == 496 && image.height == 524)
        #expect(result.width == image.width && result.height == image.height)
        try #require(result.tiles.count == 4)
        let buffer = result.pixelBuffer
        #expect(buffer.storage == .rgba8)
        for (i, tile) in result.tiles.enumerated() {
            #expect(tile.rect == CGRect(x: 6 + i % 2 * 244, y: 34 + i / 2 * 244, width: 240, height: 240))
            #expect(result.tiles.prefix(i).allSatisfy { !$0.rect.intersects(tile.rect) })
            #expect(tile.timecode == Timecode(frameNumber: Int64(i), rate: .fps25))
            #expect(tile.frameIdentity.presentationIndex == i)
            #expect(tile.pts == tile.frameIdentity.normalizedTimelinePTS)
            #expect(tile.pts.cmTime.seconds == Double(i) / 25)
            #expect(tile.packetSize > 0)
            let center = Int(tile.rect.midY) * buffer.bytesPerRow + Int(tile.rect.midX) * 4
            for channel in 0..<3 {
                let code = buffer.data[center + channel]
                #expect(i == channel || i == 3 ? code > 210 : code < 55)
            }
            var ink = 0
            for y in (Int(tile.rect.maxY) - 18)..<Int(tile.rect.maxY) {
                for x in Int(tile.rect.minX)..<Int(tile.rect.maxX) {
                    let p = y * buffer.bytesPerRow + x * 4
                    if buffer.data[p] > 200 && buffer.data[p + 1] > 200 && buffer.data[p + 2] > 200 { ink += 1 }
                }
            }
            #expect(ink > 10)
        }
    }

    @Test func orderingIntervalAndSceneCuts() async throws {
        let url = try SheetMovie.write([16, 16, 235, 235])
        defer { try? FileManager.default.removeItem(at: url) }
        var request = ContactSheetRequest(source: .file(url), selection: .explicitTargets([.frameIndex(3), .frameIndex(0)]),
                                          layout: .init(columns: 2, tileWidth: 64, tileHeight: 48, stampLabels: false),
                                          frameRate: .fps29_97, dropFrame: true, startFrame: 1_800)
        let manual = try await PsychoFrameTools.generateContactSheet(request)
        #expect(manual.tiles.map { $0.frameIdentity.presentationIndex } == [3, 0])
        #expect(manual.tiles.first?.timecode.description == "00:01:00;05")
        request.selection = .interval(seconds: 0.08)
        let interval = try await PsychoFrameTools.generateContactSheet(request)
        #expect(interval.tiles.map { $0.frameIdentity.presentationIndex } == [0, 2])
        request.selection = .sceneCuts(maxCount: 1)
        let cuts = try await PsychoFrameTools.generateContactSheet(request)
        #expect(cuts.tiles.map { $0.frameIdentity.presentationIndex } == [2])
    }

    @Test func limitsAndCancellation() async throws {
        let url = try SheetMovie.write([100])
        defer { try? FileManager.default.removeItem(at: url) }
        var request = ContactSheetRequest(source: .file(url), selection: .evenlySpaced(count: 1),
                                          layout: .init(columns: Int.max, rows: Int.max))
        await #expect(throws: ContactSheetError.canvasLimitExceeded) {
            try await PsychoFrameTools.generateContactSheet(request)
        }
        request.layout = .init(columns: 1, tileWidth: 128, tileHeight: 128)
        request.maxCanvasBytes = 100
        await #expect(throws: ContactSheetError.canvasLimitExceeded) {
            try await PsychoFrameTools.generateContactSheet(request)
        }
        request.maxCanvasBytes = 1 << 20
        let task = Task { [request] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PsychoFrameTools.generateContactSheet(request)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
