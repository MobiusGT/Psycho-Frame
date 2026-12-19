import Foundation
import Testing
@testable import PsychoFrame

struct FrameDiffScannerTests {
    private func frame(_ value: Int, at index: Int = 0, bits: Int = 8, outside: Int? = nil) throws -> SoftwareVideoFrame {
        var bytes = Data()
        for y in 0..<4 {
            for x in 0..<4 {
                let sample = x < 2 && y < 2 ? value : outside ?? value
                bytes.append(UInt8(truncatingIfNeeded: sample))
                if bits > 8 { bytes.append(UInt8(sample >> 8)) }
            }
        }
        let plane = try SoftwarePlaneDescriptor(width: 4, height: 4, bytesPerRow: bits == 8 ? 4 : 8,
                                                bitDepth: bits == 8 ? 8 : 16, validBitDepth: bits)
        return try SoftwareVideoFrame(data: bytes, planes: [plane], chromaSubsampling: .gray,
                                      codedSize: .init(width: 4, height: 4), identity: identity(index),
                                      colorProvenance: .init(container: nil))
    }

    private func identity(_ index: Int) -> FrameIdentity {
        .init(sourceID: UUID(), streamIndex: 0, normalizedTimelinePTS: .init(rawPTS: Int64(index), timebase: .init(1, 25)),
              presentationIndex: index, decodePath: .offClockSoftware, timestampProvenance: .pts, timingConfidence: .exact)
    }

    private var roi: RegionOfInterest { .normalized(CGRect(x: 0, y: 0, width: 0.5, height: 0.5)) }
    private var request: FrameDifferenceScanRequest {
        .init(leader: .file(URL(fileURLWithPath: "/leader")), follower: .file(URL(fileURLWithPath: "/follower")))
    }

    @Test(arguments: [8, 10])
    func analyticalPSNR(bits: Int) throws {
        let step = bits == 8 ? 1 : 2
        let a = try frame(100, bits: bits)
        let b = try frame(100 + step, bits: bits, outside: 0)
        let result = try PsychoFrameTools.computePSNR(a, b, domain: .rawYCbCr, regionOfInterest: roi)
        let expected = 20 * log10(bits == 8 ? 255.0 : 1023.0 / 2)
        #expect(abs(result.psnr - expected) < 1e-10)
        #expect(result.meanAbsoluteDelta == Double(step))
        #expect(result.resolvedROIPixelRect == CGRect(x: 0, y: 0, width: 2, height: 2))
        #expect(result.provenance.resolvedROIPixelRect == result.resolvedROIPixelRect)
    }

    @Test func regionIsolationAndValidation() throws {
        let a = try frame(62)
        let b = try frame(62, outside: 250)
        for domain: MeasurementDomain in [.rawYCbCr, .normalizedRGB, .linearRGB, .toneMappedSDR] {
            let result = try PsychoFrameTools.computeSSIM(a, b, domain: domain, regionOfInterest: roi)
            #expect(result.psnr == .infinity)
            #expect(result.ssim == 1)
        }
        var options = request
        options.regionOfInterest = roi
        var pairs = FramePairAccumulator(options)
        #expect(try pairs.inspect(a, b).sample.kind == .identical)
        let invalid: [CGRect] = [.zero, CGRect(x: 1, y: 1, width: 4, height: 4), CGRect(x: 2, y: 1, width: -1, height: 1),
                                 CGRect(x: CGFloat.nan, y: 1, width: 1, height: 1), CGRect(x: -1, y: 0, width: 2, height: 1)]
        for rect in invalid {
            #expect(throws: FrameMetricError.invalidRegionOfInterest) {
                try PsychoFrameTools.compareFrames(a, b, domain: .rawYCbCr, regionOfInterest: .pixels(rect))
            }
        }
        let crop = VideoCropRect(x: 1, y: 1, width: 3, height: 3)
        #expect(try roi.resolvePixelRect(for: a.codedSize, containerCropRect: crop) == CGRect(x: 1, y: 1, width: 2, height: 2))
    }

    @Test(arguments: [ChromaSubsampling.yuv420, .yuv422])
    func oddChromaWindow(_ sampling: ChromaSubsampling) throws {
        let rows = sampling == .yuv420 ? 2 : 4
        let planes = try [SoftwarePlaneDescriptor(width: 4, height: 4, bytesPerRow: 4, bitDepth: 8),
                          SoftwarePlaneDescriptor(width: 2, height: rows, bytesPerRow: 4, bitDepth: 8, byteOffset: 16, components: 2)]
        let a = try SoftwareVideoFrame(data: Data(repeating: 128, count: 32), planes: planes, chromaSubsampling: sampling,
                                       codedSize: .init(width: 4, height: 4), identity: identity(0), colorProvenance: .init(container: nil))
        let area = RegionOfInterest.pixels(CGRect(x: 1, y: 1, width: 2, height: 3))
        let result = try PsychoFrameTools.compareFrames(a, a, domain: .rawYCbCr, regionOfInterest: area)
        #expect(result.planes.map(\.sampleCount) == (rows == 2 ? [6, 4, 4] : [6, 6, 6]))
    }

    @Test func timingSpansAndAnomalies() throws {
        var pairs = FramePairAccumulator(request)
        var report = FrameDifferenceReport()
        let equal = try pairs.inspect(frame(10), frame(10))
        #expect(equal.sample.kind == .identical)
        let drift = try pairs.inspect(frame(20, at: 1), frame(20, at: 2))
        #expect(drift.sample.hasTimingDrift && drift.sample.kind == .identical)
        #expect(drift.sample.timingDeltaSeconds == 0.04)
        let start = try pairs.inspect(frame(30, at: 2), frame(32, at: 2))
        let peak = try pairs.inspect(frame(40, at: 3), frame(80, at: 3))
        for update in [equal, drift, start, peak, equal] { report.append(update, limit: 10) }
        #expect(report.timingOnlyDriftCount == 1)
        #expect(report.differingFrameCount == 2)
        #expect(report.spans == [.init(first: start.sample, last: peak.sample, count: 2)])
        #expect(report.peakDifferenceSample == peak.sample)
        let events = try [pairs.inspect(frame(40), frame(90)), pairs.inspect(frame(50), frame(90)),
                          pairs.inspect(nil, frame(30)), pairs.inspect(frame(40), nil), pairs.inspect(frame(50), nil, gap: true)]
        for event in events { report.append(event, limit: 10) }
        #expect(report.anomalies.map(\.kind) == [.duplicateInLeader, .duplicateInFollower, .insertedInFollower, .missingInFollower, .unmatchedGap])
    }

    @Test func toleranceAndBoundedDetails() throws {
        var options = request
        options.requireBitExact = false
        options.maxAbsoluteDeltaThreshold = 2
        var pairs = FramePairAccumulator(options)
        let minor = try pairs.inspect(frame(20), frame(22))
        #expect(!minor.sample.isBitExact && !minor.sample.differs)
        let major = try pairs.inspect(frame(40), frame(43))
        var report = FrameDifferenceReport()
        for update in [major, minor, major] { report.append(update, limit: 1) }
        #expect(report.truncated && report.spans.count == 1)
        #expect(report.differingFrameCount == 2 && report.spans[0].count == 1)
    }

    @Test func navigationOffsetAndCancellation() async throws {
        let leader = try SheetMovie.write([32, 56, 80, 104, 128, 152])
        defer { try? FileManager.default.removeItem(at: leader) }
        let follower = try SheetMovie.write([32, 56, 130, 104, 178, 152])
        defer { try? FileManager.default.removeItem(at: follower) }
        var input = FrameDifferenceScanRequest(leader: .file(leader), follower: .file(follower))
        let first = try await PsychoFrameTools.findFirstDifference(input)
        #expect(first?.leader?.presentationIndex == 2)
        let next = try await PsychoFrameTools.findNextDifference(input, after: .frameIndex(2))
        #expect(next?.leader?.presentationIndex == 4)
        let report = try await PsychoFrameTools.scanFrameDifferences(input)
        #expect(report.totalPairsInspected == 6 && report.differingFrameCount == 2)
        #expect(report.spans.map { $0.first.leader?.presentationIndex } == [2, 4])
        let stream = PsychoFrameTools.streamFrameDifferences(input)
        let task = Task {
            var iterator = stream.makeAsyncIterator()
            let firstUpdate = try await iterator.next()
            try #require(firstUpdate?.inspected == 1)
            withUnsafeCurrentTask { $0?.cancel() }
            // AsyncThrowingStream can terminate before re-entering the unfolding closure.
            do { return try await iterator.next() == nil }
            catch is CancellationError { return true }
        }
        #expect(try await task.value)
        let cancelledSearch = Task { [input] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PsychoFrameTools.findFirstDifference(input)
        }
        await #expect(throws: CancellationError.self) { try await cancelledSearch.value }
        input.comparisonOffset = .frames(1)
        input.timeRange = RationalTime(milliseconds: 40)...RationalTime(milliseconds: 120)
        let shifted = try await PsychoFrameTools.scanFrameDifferences(input)
        #expect(shifted.totalPairsInspected == 3 && shifted.differingFrameCount == 3)
        #expect(shifted.spans.first?.first.follower?.presentationIndex == 2)
    }
}

// A 16x16 baseline AVC track, one unfiltered I_PCM macroblock per IDR.
// Every decoded code is specified directly, independent of a system encoder.
enum SheetMovie {
    private struct Bits {
        var bytes = [UInt8]()
        var count = 0

        mutating func put(_ value: Int, _ width: Int = 1) {
            for shift in (0..<width).reversed() {
                if count % 8 == 0 { bytes.append(0) }
                bytes[count / 8] |= UInt8((value >> shift) & 1) << (7 - count % 8)
                count += 1
            }
        }

        mutating func ue(_ value: Int) {
            let width = Int.bitWidth - (value + 1).leadingZeroBitCount
            put(value + 1, width * 2 - 1)
        }

        mutating func finish() -> Data {
            put(1)
            return Data(bytes)
        }
    }

    private static func parameterSets() -> Data {
        var sps = Bits()
        sps.put(66, 8)
        sps.put(0, 8)
        sps.put(10, 8)
        for value in [0, 0, 2, 1] { sps.ue(value) }
        sps.put(0)
        sps.ue(0)
        sps.ue(0)
        sps.put(0b1100, 4)
        let sequence = Data([0x67]) + sps.finish()
        var pps = Bits()
        pps.ue(0)
        pps.ue(0)
        pps.put(0, 2)
        for _ in 0..<3 { pps.ue(0) }
        pps.put(0, 3)
        for _ in 0..<3 { pps.ue(0) }
        pps.put(0, 3)
        let picture = Data([0x68]) + pps.finish()
        var record = Data([1, 66, 0, 10, 255, 225, 0, UInt8(sequence.count)])
        record.append(sequence)
        record.append(contentsOf: [1, 0, UInt8(picture.count)])
        record.append(picture)
        return box("avcC", record)
    }

    private static func sample(_ index: Int, _ y: UInt8, _ cb: UInt8, _ cr: UInt8) -> Data {
        var bits = Bits()
        bits.ue(0)
        bits.ue(2)
        bits.ue(0)
        bits.put(0, 4)
        bits.ue(index % 2)
        bits.put(0, 2)
        bits.ue(0)
        bits.ue(25)
        var nal = Data([0x65]) + Data(bits.bytes)
        nal.append(Data(repeating: y, count: 256))
        nal.append(Data(repeating: cb, count: 64))
        nal.append(Data(repeating: cr, count: 64))
        nal.append(128)
        return words(nal.count) + nal
    }

    private static func words(_ values: Int...) -> Data {
        var data = Data()
        for value in values {
            withUnsafeBytes(of: UInt32(value).bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        words(payload.count + 8) + Data(type.utf8) + payload
    }

    static func write(_ luma: [UInt8], chroma: [(UInt8, UInt8)] = []) throws -> URL {
        let count = luma.count
        let samples = luma.enumerated().map { i, y in
            let uv: (UInt8, UInt8) = chroma.isEmpty ? (128, 128) : chroma[i]
            return sample(i, y, uv.0, uv.1)
        }
        let ftyp = box("ftyp", Data("isom".utf8) + words(0) + Data("isomavc1".utf8))
        let mdat = box("mdat", samples.reduce(Data(), +))
        let matrix = words(65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
        let movie = box("mvhd", words(0, 0, 0, 25, count, 65536, 1 << 24, 0, 0) + matrix + words(0, 0, 0, 0, 0, 0, 2))
        let track = box("tkhd", words(7, 0, 0, 1, 0, count, 0, 0, 0, 0) + matrix + words(16 << 16, 16 << 16))
        let media = box("mdhd", words(0, 0, 0, 25, count, 0))
        let handler = box("hdlr", words(0, 0) + Data("vide".utf8) + words(0, 0, 0, 0))
        let info = box("dinf", box("dref", words(0, 1) + box("url ", words(1))))
        var description = words(0, 1, 0, 0, 0, 0, 0x00100010, 72 << 16, 72 << 16, 0)
        description.append(contentsOf: [0, 1])
        description.append(Data(count: 32))
        description.append(words(0x0018FFFF))
        description.append(parameterSets())
        var table = box("stsd", words(0, 1) + box("avc1", description))
        table.append(box("stts", words(0, 1, count, 1)))
        table.append(box("stsc", words(0, 1, 1, count, 1)))
        table.append(box("stsz", words(0, 0, count) + samples.reduce(Data()) { $0 + words($1.count) }))
        table.append(box("stco", words(0, 1, ftyp.count + 8)))
        let minf = box("minf", box("vmhd", words(1, 0, 0)) + info + box("stbl", table))
        let moov = box("moov", movie + box("trak", track + box("mdia", media + handler + minf)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try (ftyp + mdat + moov).write(to: url)
        return url
    }
}
