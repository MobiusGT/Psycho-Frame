import CReelDeps
import CryptoKit
import Foundation
import PsychoFrame
import Testing

struct FrameExtractorTests {
    @Test func groupedGOPsAndDuplicateRequests() async throws {
        let url = try PCMClip.write(count: 20) { frame, _, _ in 40 + frame }
        defer { try? FileManager.default.removeItem(at: url) }
        let extractor = FrameExtractor(configuration: .init(source: .file(url), av1FilmGrainPolicy: .bypass))
        let indices = [13, 2, 14, 1, 13]
        let requests = indices.map { FrameExtractionRequest(target: .frameIndex($0)) }
        let results = try await extractor.extractBatch(requests)
        #expect(results.map(\.requestID).sorted() == requests.map(\.requestID).sorted())
        for result in results {
            let slot = try #require(requests.firstIndex { $0.requestID == result.requestID })
            let number = indices[slot]
            var data = Data(repeating: UInt8(40 + number), count: 64 * 64)
            data.append(Data(repeating: 128, count: 64 * 32))
            #expect(result.frame.allPlaneSHA256() == Data(SHA256.hash(data: data)))
            #expect(result.frame.identity.presentationIndex == number)
            #expect(result.frame.identity.requestID == result.requestID)
            #expect(!result.provenance.decode.av1FilmGrainApplied)
        }
        #expect(extractor.statistics.seeks == 1)
        #expect(extractor.statistics.decodedFrames == 8)
        let result = try await extractor.extractBatch([.init(target: .pts(.init(milliseconds: 40)))])
        #expect(result.first?.frame.identity.presentationIndex == 2)
        #expect(extractor.statistics.indexBuilds == 1)
    }

    @Test func zscaleAndCorrections() async throws {
        let url = try PCMClip.write(count: 5, depth: 10, interlaced: true) { _, _, _ in 513 }
        defer { try? FileManager.default.removeItem(at: url) }
        let corrections = ColorOverride(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .limited,
                                        chromaLocation: .center, fieldOrder: .progressive)
        let extractor = FrameExtractor(configuration: .init(source: .file(url), defaultColorOverride: corrections))
        let options = ZScaleOutputOptions(size: .init(width: 32, height: 32), kernel: .spline36, dither: .errorDiffusion,
                                          pixelFormat: "yuv420p")
        let results = try await extractor.extractBatch([.init(target: .frameIndex(0), output: options)])
        let result = try #require(results.first)
        #expect(result.frame.codedSize == options.size)
        #expect(result.frame.planes[0].validBitDepth == 8)
        #expect(result.frame.fieldOrder == .progressive)
        #expect(result.frame.chromaLocation == .center)
        #expect(result.provenance.color.override == corrections)
        #expect(result.provenance.processing.resizeKernel == "spline36")
        #expect(result.provenance.decode.bitDepth == 10)
        #expect(result.provenance.precision.outputFormat == "yuv420p")
        let pixel = try #require(result.frame.withRow(plane: 0, row: 10) { $0[8] })
        #expect((127...130).contains(pixel))
    }

    @Test func pullPauseAndCancel() async throws {
        let url = try PCMClip.write(count: 10) { frame, _, _ in 40 + frame }
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = ResourceBudgetCoordinator(configuration: .init(cpuFrameBytes: 65536, gpuTextureBytes: 0,
                                                                     decoderRetentionBytes: 65536, cacheBytes: 0, maxInFlightRequests: 1))
        let extractor = FrameExtractor(configuration: .init(source: .file(url), resourceBudget: budget))
        let requests = (0..<10).map { FrameExtractionRequest(target: .frameIndex($0)) }
        let stream = extractor.streamBatch(requests)
        #expect(extractor.statistics.decodedFrames == 0)
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
        extractor.pause()
        let resume = Task {
            try await Task.sleep(for: .milliseconds(25))
            #expect(extractor.statistics.decodedFrames == 1)
            extractor.resume()
        }
        _ = try await iterator.next()
        try await resume.value
        extractor.pause()
        let task = Task {
            var pending = stream.makeAsyncIterator()
            _ = try await pending.next()
        }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await budget.snapshot().inFlightRequests == 0)
        #expect(extractor.statistics.decodedFrames == 2)
    }

    @Test func sceneBoundaryHashesAndBars() async throws {
        let url = try PCMClip.write(count: 12) { frame, x, y in
            if y < 8 || y >= 56 { return 16 }
            return frame < 6 ? 40 + x : 220 - x
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let extractor = FrameExtractor(configuration: .init(source: .file(url)))
        let scan = try await extractor.scanVisualFeatures(workingHeight: 64)
        #expect(scan.sceneCuts.map(\.frameIndex) == [6])
        try #require(scan.signatures.count == 12)
        #expect(scan.signatures[0].hammingDistance(to: scan.signatures[5]) == 0)
        #expect(scan.signatures[0].hammingDistance(to: scan.signatures[6]) >= 40)
        let area = try #require(scan.activeArea)
        #expect(area.rect == CGRect(x: 0, y: 8, width: 64, height: 48))
        #expect(area.confidence == 1 && area.sampledFrameCount == 12)
        #expect(extractor.statistics.decodedFrames == 12)
        #expect(extractor.statistics.seeks == 0 && extractor.statistics.indexBuilds == 0)
    }

    @Test func dav1dGrainControl() throws {
        let codec = try #require(avcodec_find_decoder_by_name("libdav1d"))
        var context = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&context) }
        let decoder = try #require(context)
        decoder.pointee.export_side_data |= AV_CODEC_EXPORT_DATA_FILM_GRAIN
        for flag: Int64 in [0, 1] {
            #expect(av_opt_set_int(decoder.pointee.priv_data, "filmgrain", flag, 0) == 0)
            var value: Int64 = -1
            #expect(av_opt_get_int(decoder.pointee.priv_data, "filmgrain", 0, &value) == 0)
            #expect(value == flag)
        }
    }
}

// H.264 I_PCM macroblocks bypass prediction and quantization. P slices contain
// intra macroblocks too, so each sample is independently known without an encoder.
enum PCMClip {
    static func write(count: Int, depth: Int = 8, interlaced: Bool = false,
                      luma: (Int, Int, Int) -> Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        var storage: UnsafeMutablePointer<AVFormatContext>?
        try #require(avformat_alloc_output_context2(&storage, nil, "mp4", url.path) >= 0)
        let mux = try #require(storage)
        var packet = av_packet_alloc()
        var success = false
        defer {
            av_packet_free(&packet)
            avio_closep(&mux.pointee.pb)
            avformat_free_context(mux)
            if !success { try? FileManager.default.removeItem(at: url) }
        }
        let sample = try #require(packet)
        let stream = try #require(avformat_new_stream(mux, nil))
        stream.pointee.time_base = AVRational(num: 1, den: 30000)
        stream.pointee.avg_frame_rate = AVRational(num: 30000, den: 1001)
        let parameters = try #require(stream.pointee.codecpar)
        parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        parameters.pointee.codec_id = AV_CODEC_ID_H264
        parameters.pointee.width = 64
        parameters.pointee.height = 64
        let headers = parameterSets(depth, interlaced)
        let extra = try #require(av_mallocz(headers.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)))
        headers.copyBytes(to: extra.assumingMemoryBound(to: UInt8.self), count: headers.count)
        parameters.pointee.extradata = extra.assumingMemoryBound(to: UInt8.self)
        parameters.pointee.extradata_size = Int32(headers.count)
        try #require(avio_open(&mux.pointee.pb, url.path, AVIO_FLAG_WRITE) >= 0)
        try #require(avformat_write_header(mux, nil) >= 0)
        for index in 0..<count {
            let bytes = slice(index % 5, depth, interlaced) { x, y in luma(index, x, y) }
            try #require(av_new_packet(sample, Int32(bytes.count)) >= 0)
            bytes.copyBytes(to: sample.pointee.data, count: bytes.count)
            sample.pointee.pts = Int64(index * 1001)
            sample.pointee.dts = sample.pointee.pts
            sample.pointee.duration = 1001
            if index % 5 == 0 { sample.pointee.flags = AV_PKT_FLAG_KEY }
            try #require(av_interleaved_write_frame(mux, sample) >= 0)
        }
        try #require(av_write_trailer(mux) >= 0)
        success = true
        return url
    }

    private static func parameterSets(_ depth: Int, _ interlaced: Bool) -> Data {
        var sps = Bits()
        sps.put(depth == 10 ? 110 : 100, 8)
        sps.put(31, 16)
        for value in [0, 1, depth - 8, depth - 8] { sps.ue(value) }
        sps.put(0, 2)
        for value in [0, 2, 1] { sps.ue(value) }
        sps.put(0, 1)
        sps.ue(3)
        sps.ue(interlaced ? 1 : 3)
        sps.put(interlaced ? 0 : 1, interlaced ? 2 : 1)
        sps.put(4, 3)
        var pps = Bits()
        pps.put(12, 4)
        pps.put(7, 3)
        pps.put(0, 3)
        pps.put(60, 6)
        return sps.nal(0x67) + pps.nal(0x68)
    }

    private static func slice(_ number: Int, _ depth: Int, _ interlaced: Bool, pixel: (Int, Int) -> Int) -> Data {
        var bits = Bits()
        bits.ue(0)
        bits.ue(number == 0 ? 2 : 0)
        bits.ue(0)
        bits.put(number, 4)
        if interlaced { bits.put(0, 1) }
        if number == 0 { bits.ue(0) }
        bits.put(0, number == 0 ? 2 : 3)
        bits.ue(0)
        bits.ue(1)
        for block in 0..<16 {
            if number != 0 { bits.ue(0) }
            bits.ue(number == 0 ? 25 : 30)
            bits.align()
            for y in 0..<16 {
                for x in 0..<16 { bits.put(pixel(block % 4 * 16 + x, block / 4 * 16 + y), depth) }
            }
            for _ in 0..<128 { bits.put(1 << (depth - 1), depth) }
        }
        return bits.nal(number == 0 ? 0x65 : 0x41)
    }

    private struct Bits {
        var bytes: [UInt8] = []
        var used = 0

        mutating func put(_ value: Int, _ width: Int) {
            for shift in (0..<width).reversed() {
                if used == 0 { bytes.append(0) }
                bytes[bytes.count - 1] |= UInt8((value >> shift) & 1) << (7 - used)
                used = (used + 1) % 8
            }
        }

        mutating func ue(_ value: Int) {
            let width = Int.bitWidth - (value + 1).leadingZeroBitCount
            put(value + 1, 2 * width - 1)
        }

        mutating func align() { if used > 0 { put(0, 8 - used) } }

        mutating func nal(_ type: UInt8) -> Data {
            put(1, 1)
            align()
            var result = Data([0, 0, 0, 1, type])
            var zeros = 0
            for byte in bytes {
                if zeros == 2 && byte < 4 {
                    result.append(3)
                    zeros = 0
                }
                result.append(byte)
                zeros = byte == 0 ? zeros + 1 : 0
            }
            return result
        }
    }
}
