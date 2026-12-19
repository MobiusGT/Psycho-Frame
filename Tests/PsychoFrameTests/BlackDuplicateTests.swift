import Foundation
import Testing
@testable import PsychoFrame

struct BlackDuplicateTests {
    private let source = MediaSource.file(URL(fileURLWithPath: "/unused"))

    private func time(_ tick: Int, scale: Int32 = 25) -> RationalTime {
        RationalTime(rawPTS: Int64(tick), timebase: .init(1, scale))
    }

    private func picture(
        _ luma: [UInt16], width: Int = 2, index: Int = 0, bits: Int = 8,
        range: ColorMetadata.Range = .limited, alignment: SampleBitAlignment = .lsb,
        chroma: UInt8 = 128, padding: UInt8 = 0
    ) throws -> SoftwareVideoFrame {
        let height = luma.count / width
        let storage = bits == 8 ? 8 : 16
        let stride = width * (storage / 8) + 1
        var bytes = Data()
        for (offset, sample) in luma.enumerated() {
            let word = alignment == .msb ? sample << (storage - bits) : sample
            bytes.append(UInt8(truncatingIfNeeded: word))
            if storage == 16 { bytes.append(UInt8(word >> 8)) }
            if offset % width == width - 1 { bytes.append(padding) }
        }
        let chromaOffset = bytes.count
        bytes.append(Data(repeating: 128, count: luma.count * 2))
        bytes[chromaOffset] = chroma
        let planes = try [
            SoftwarePlaneDescriptor(width: width, height: height, bytesPerRow: stride,
                                    bitDepth: storage, validBitDepth: bits, bitAlignment: alignment),
            SoftwarePlaneDescriptor(width: width, height: height, bytesPerRow: width,
                                    bitDepth: 8, byteOffset: chromaOffset),
            SoftwarePlaneDescriptor(width: width, height: height, bytesPerRow: width,
                                    bitDepth: 8, byteOffset: chromaOffset + luma.count)
        ]
        let identity = FrameIdentity(
            sourceID: UUID(), streamIndex: 0, originalDuration: time(1),
            normalizedTimelinePTS: time(index), presentationIndex: index, decodePath: .offClockSoftware,
            timestampProvenance: .pts, timingConfidence: .exact)
        let color = ColorMetadata(range: range, bitDepth: bits)
        return try SoftwareVideoFrame(
            data: bytes, planes: planes, chromaSubsampling: .yuv444, codedSize: .init(width: width, height: height),
            identity: identity, colorProvenance: .init(container: color))
    }

    @Test(arguments: [8, 10, 12, 16])
    func limitedBlack(bits: Int) throws {
        let code = UInt16(16 << (bits - 8))
        var scan = try BlackDuplicateAccumulator(.init(source: source))
        let frame = try picture([code, code], bits: bits, alignment: bits == 10 ? .msb : .lsb)
        _ = try scan.append(frame, end: time(1))
        let span = try #require(try scan.finish().blackSpan)
        #expect(span.meanNormalizedLuma == 0)
        #expect(span.maxNormalizedLuma == 0)
        #expect(span.firstFrameIdentity == frame.identity)
        #expect(span.lastFrameIdentity == frame.identity)
        #expect(span.duration == time(1))
    }

    @Test func fullRangeTenBit() throws {
        var scan = try BlackDuplicateAccumulator(.init(source: source))
        _ = try scan.append(picture([64, 64], bits: 10, range: .full), end: time(1))
        let result = try scan.finish()
        #expect(result.totalBlackFrames == 0)
        var measured = try BlackDuplicateAccumulator(.init(source: source, blackLumaThreshold: 0.07))
        _ = try measured.append(picture([64, 64], bits: 10, range: .full), end: time(1))
        #expect(try measured.finish().blackSpan?.meanNormalizedLuma == 64.0 / 1023)
    }

    @Test func halfFloatSignal() throws {
        var scan = try BlackDuplicateAccumulator(.init(
            source: source, blackLumaThreshold: 0.5, usesFloat16Luma: true))
        let frame = try picture([0, Float16(0.5).bitPattern], bits: 16, range: .full)
        _ = try scan.append(frame, end: time(1))
        let span = try #require(try scan.finish().blackSpan)
        #expect(span.meanNormalizedLuma == 0.25)
        #expect(span.maxNormalizedLuma == 0.5)
    }

    @Test func activeAreaExcludesBars() throws {
        let frame = try picture([16, 16, 235, 235, 235, 235, 16, 16])
        var entire = try BlackDuplicateAccumulator(.init(source: source, blackPixelFractionThreshold: 0.5))
        _ = try entire.append(frame, end: time(1))
        #expect(try entire.finish().blackSpan?.meanNormalizedLuma == 0.5)
        for area in [CGRect(x: 0, y: 0.25, width: 1, height: 0.5), CGRect(x: 0, y: 1, width: 2, height: 2)] {
            var cropped = try BlackDuplicateAccumulator(.init(
                source: source, blackPixelFractionThreshold: 0.5, analysisRect: area))
            _ = try cropped.append(frame, end: time(1))
            #expect(try cropped.finish().blackSpan == nil)
        }
    }

    @Test func exactIgnoresPaddingButDetectsOneChromaBit() throws {
        var scan = try BlackDuplicateAccumulator(.init(source: source))
        let reference = try picture([110, 110], index: 5)
        _ = try scan.append(reference, end: time(6))
        _ = try scan.append(picture([110, 110], index: 6, padding: 255), end: time(7))
        let change = try scan.append(picture([110, 110], index: 7, chroma: 129), end: time(8))
        let run = try #require(change.duplicateRun)
        #expect(run.referenceIdentity == reference.identity)
        #expect(run.referenceFrameIndex == 5)
        #expect(run.referencePTS == time(5))
        #expect(run.duplicateStartFrameIndex == 6)
        #expect(run.duplicateEndFrameIndex == 6)
        #expect(run.duplicateCount == 1)
        #expect(run.totalRunLength == 2)
        #expect(run.duration == time(2))
        #expect(run.isBitExact)
        #expect(try scan.finish().totalDuplicateFrames == 1)
    }

    @Test func nearComparesAgainstFixedReference() throws {
        var scan = try BlackDuplicateAccumulator(.init(
            source: source, duplicateDetectionMode: .nearDuplicate(maxMeanAbsoluteLumaDelta: 0.003, maxPeakLumaDelta: 0.005)))
        _ = try scan.append(picture([100, 100]), end: time(1))
        _ = try scan.append(picture([101, 100], index: 1), end: time(2))
        let drift = try scan.append(picture([102, 100], index: 2), end: time(3))
        let run = try #require(drift.duplicateRun)
        #expect(!run.isBitExact)
        #expect(run.duplicateCount == 1)
        #expect(abs(run.maxObservedLumaMAD - 0.5 / 219) < 1e-12)
        #expect(abs(run.maxObservedLumaPeakDelta - 1.0 / 219) < 1e-12)
        _ = try scan.append(picture([102, 100], index: 3, chroma: 129), end: time(4))
        let chroma = try #require(try scan.finish().duplicateRun)
        #expect(!chroma.isBitExact)
        #expect(chroma.maxObservedLumaMAD == 0)
        #expect(chroma.maxObservedLumaPeakDelta == 0)
    }

    @Test func minimumLengthsAndFinalFlush() throws {
        var scan = try BlackDuplicateAccumulator(.init(
            source: source, minimumBlackRunFrames: 3, minimumDuplicateCount: 2))
        for (index, code) in [16, 16, 235, 16, 16, 16].enumerated() {
            let frame = try picture([UInt16(code), UInt16(code)], index: index)
            let update = try scan.append(frame, end: time(index + 1))
            #expect(update.blackSpan == nil)
            #expect(update.duplicateRun == nil)
        }
        let final = try scan.finish()
        #expect(final.totalFramesScanned == 6)
        #expect(final.totalBlackFrames == 3)
        #expect(final.totalDuplicateFrames == 2)
        #expect(final.blackSpan?.startFrameIndex == 3)
        #expect(final.duplicateRun?.referenceFrameIndex == 3)
    }

    @Test func invalidSettingsAndEmptyArea() throws {
        #expect(throws: (any Error).self) {
            try BlackDuplicateAccumulator(.init(source: source, blackLumaThreshold: .nan))
        }
        var scan = try BlackDuplicateAccumulator(.init(
            source: source, analysisRect: CGRect(x: 10, y: 10, width: 2, height: 2)))
        let frame = try picture([16, 16])
        #expect(throws: (any Error).self) { try scan.append(frame, end: time(1)) }
    }

    @Test func syntheticMovie() async throws {
        let url = try ScanMovie.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try await PsychoFrameTools.scanBlackAndDuplicateFrames(.init(source: .file(url)))
        #expect(report.totalFramesScanned == 6)
        #expect(report.totalBlackFrames == 2)
        #expect(report.totalDuplicateFrames == 3)
        #expect(report.provenance?.decode.path == .offClockSoftware)
        try #require(report.blackSpans.count == 1)
        let span = report.blackSpans[0]
        #expect(span.startFrameIndex == 0)
        #expect(span.endFrameIndex == 1)
        #expect(span.startPTS.normalizedPTS == 0)
        #expect(span.endPTS.normalizedPTS == 1)
        #expect(span.frameCount == 2)
        #expect(span.duration == time(2))
        #expect(span.meanNormalizedLuma == 0)
        #expect(span.maxNormalizedLuma == 0)
        #expect(report.duplicateRuns.map(\.referenceFrameIndex) == [0, 2])
        #expect(report.duplicateRuns.map(\.duplicateStartFrameIndex) == [1, 3])
        #expect(report.duplicateRuns.map(\.duplicateEndFrameIndex) == [1, 4])
        #expect(report.duplicateRuns.map(\.duplicateCount) == [1, 2])
        #expect(report.duplicateRuns.map(\.duration) == [time(2), time(3)])
        #expect(report.duplicateRuns.allSatisfy { $0.isBitExact })
    }

    @Test func inclusiveSubrangeAndOverride() async throws {
        let url = try ScanMovie.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let request = BlackDuplicateScanRequest(
            source: .file(url), timeRange: time(2, scale: 50)...time(8, scale: 50),
            colorOverride: .init(range: .full))
        let report = try await PsychoFrameTools.scanBlackAndDuplicateFrames(request)
        #expect(report.totalFramesScanned == 4)
        #expect(report.totalBlackFrames == 0)
        #expect(report.provenance?.color.effective.range == .full)
        #expect(report.duplicateRuns.map(\.referenceFrameIndex) == [2])
        #expect(report.duplicateRuns.map(\.duplicateEndFrameIndex) == [4])
    }

    @Test func retimedSelectionUsesOutputIntervals() async throws {
        let url = try ScanMovie.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let request = BlackDuplicateScanRequest(
            source: .file(url), timeRange: time(2, scale: 50)...time(4, scale: 50),
            transform: .assumeFPS(.init(50, 1)))
        let report = try await PsychoFrameTools.scanBlackAndDuplicateFrames(request)
        #expect(report.totalFramesScanned == 3)
        #expect(report.duplicateRuns.map(\.referenceFrameIndex) == [2])
        #expect(report.duplicateRuns.map(\.duration) == [time(3, scale: 50)])
    }

    @Test func cancelBetweenPulls() async throws {
        let url = try ScanMovie.write()
        defer { try? FileManager.default.removeItem(at: url) }
        let consumer = Task {
            let stream = PsychoFrameTools.streamBlackAndDuplicateScan(.init(source: .file(url)))
            var iterator = stream.makeAsyncIterator()
            let first = try await iterator.next()
            try #require(first?.totalFramesScanned == 1)
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let next = try await iterator.next()
                #expect(next == nil)
            } catch is CancellationError {
                #expect(Task.isCancelled)
            }
        }
        try await consumer.value
    }
}

// One 16x16 I_PCM macroblock per IDR. Each access unit carries literal Y, Cb and Cr bytes.
// A single MP4 chunk at 25 fps keeps the expected PTS and duration in whole ticks.
private enum ScanMovie {
    static func write() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        let header = box("ftyp", text("isom"), words(512), text("isomavc1"))
        let levels: [UInt8] = [16, 16, 200, 200, 200, 80]
        var samples = Data()
        for (index, level) in levels.enumerated() {
            let slice: [UInt8] = index.isMultiple(of: 2) ? [0xb8, 0x48, 0x68] : [0xb8, 0x22, 0x1a]
            samples.append(words(389))
            samples.append(0x65)
            samples.append(contentsOf: slice)
            samples.append(Data(repeating: level, count: 256))
            samples.append(Data(repeating: 128, count: 128))
            samples.append(0x80)
        }
        let table = sampleTable(offset: header.count + 8, count: levels.count)
        let file = header + box("mdat", samples) + movie(table: table, count: levels.count)
        try file.write(to: url)
        return url
    }

    private static func sampleTable(offset: Int, count: Int) -> Data {
        let config = box("avcC", Data([
            1, 66, 0xc0, 10, 0xff, 0xe1, 0, 6, 0x67, 66, 0xc0, 10, 0xda, 0x79,
            1, 0, 4, 0x68, 0xce, 0x38, 0x80
        ]))
        let entry = box("avc1", words(0, 1), Data(count: 16), words(0x00100010, 72 << 16, 72 << 16, 0),
                        Data([0, 1]), Data(count: 32), words(0x0018ffff), config)
        return box("stbl", box("stsd", words(0, 1), entry), box("stts", words(0, 1, count, 1)),
                   box("stsc", words(0, 1, 1, count, 1)), box("stsz", words(0, 393, count)),
                   box("stco", words(0, 1, offset)))
    }

    private static func movie(table: Data, count: Int) -> Data {
        let matrix = words(65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
        let clock = words(0, 0, 0, 25, count)
        let header = box("mvhd", clock, words(65536, 1 << 24, 0, 0), matrix, Data(count: 24), words(2))
        let track = box("tkhd", words(7, 0, 0, 1, 0, count), Data(count: 16), matrix, words(16 << 16, 16 << 16))
        let handler = box("hdlr", words(0, 0), text("vide"), Data(count: 13))
        let data = box("dinf", box("dref", words(0, 1), box("url ", words(1))))
        let info = box("minf", box("vmhd", words(1, 0, 0)), data, table)
        let media = box("mdia", box("mdhd", clock, words(0x55c40000)), handler, info)
        return box("moov", header, box("trak", track, media))
    }

    private static func box(_ type: String, _ parts: Data...) -> Data {
        let payload = parts.reduce(into: Data()) { $0.append($1) }
        return words(payload.count + 8) + text(type) + payload
    }

    private static func text(_ value: String) -> Data { Data(value.utf8) }

    private static func words(_ values: Int...) -> Data {
        var data = Data()
        for value in values {
            withUnsafeBytes(of: UInt32(value).bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
