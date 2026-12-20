import CReelDeps
import CoreGraphics
import Foundation
import PsychoFrame
import Testing

struct FilterPipelineColorAccuracyTests {
    private static let stillConfig = PsychoFrameConfiguration(enabledCapabilities: [.hdrStillExport, .videoScopes])

    // MARK: - Bug 1: Planar RGB (gbrp* / gbrp16le) Channel-Order Accuracy

    @Test(arguments: ["gbrp", "gbrp10le", "gbrp12le", "gbrp16le", "gbrpf32le", "gbrap", "gbrap16le", "gbrapf32le"])
    func planarRGBPreservesCanonicalChannelOrder(pixelFormat: String) async throws {
        // 4 vertical color bars across 64x64: Red, Green, Blue, Yellow (BT.709 limited-range YCbCr).
        let bars: [(y: Int, cb: Int, cr: Int, expected: SIMD3<Double>)] = [
            (63, 102, 240, SIMD3(1.0, 0.0, 0.0)),   // Red
            (173, 42, 26, SIMD3(0.0, 1.0, 0.0)),    // Green
            (32, 240, 118, SIMD3(0.0, 0.0, 1.0)),   // Blue
            (219, 16, 138, SIMD3(1.0, 1.0, 0.0))    // Yellow
        ]
        let url = try ColorBarClip.write(width: 64, height: 64) { x, _ in
            let bar = bars[min(3, x / 16)]
            return (bar.y, bar.cb, bar.cr)
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let extractor = FrameExtractor(configuration: .init(source: .file(url)))
        let request = FrameExtractionRequest(
            target: .frameIndex(0),
            output: ZScaleOutputOptions(kernel: .point, dither: .none, pixelFormat: pixelFormat)
        )
        let result = try #require(try await extractor.extractBatch([request]).first)
        #expect(result.frame.chromaSubsampling == .rgb)
        let expectedPlanes = pixelFormat.hasPrefix("gbrap") ? 4 : (pixelFormat.hasPrefix("gbrp") ? 3 : 1)
        #expect(result.frame.planes.count == expectedPlanes)

        // Verify HDRColorSampler reads exact Red, Green, Blue, Yellow (not G-B-R swapped).
        for (index, bar) in bars.enumerated() {
            let point = CGPoint(x: (Double(index) + 0.5) / 4.0, y: 0.5)
            let sample = try PsychoFrameTools.sampleFrameColor(in: result.frame, at: point)
            #expect(abs(sample.encodedRGB.x - bar.expected.x) < 0.02,
                    "\(pixelFormat) bar \(index) R expected \(bar.expected.x), got \(sample.encodedRGB.x)")
            #expect(abs(sample.encodedRGB.y - bar.expected.y) < 0.02,
                    "\(pixelFormat) bar \(index) G expected \(bar.expected.y), got \(sample.encodedRGB.y)")
            #expect(abs(sample.encodedRGB.z - bar.expected.z) < 0.02,
                    "\(pixelFormat) bar \(index) B expected \(bar.expected.z), got \(sample.encodedRGB.z)")
        }

        // Verify HDRStillExporter PNG round-trip preserves exact Red, Green, Blue, Yellow channels.
        let exported = try PsychoFrameTools.encodeStillPNG(
            result.frame,
            options: .init(configuration: Self.stillConfig, mode: .sdrToneMapped(targetPeakNits: 100, bitDepth: .bit16))
        )
        let decoded = try PsychoFrameTools.decodeStillImage(from: exported.pngData)
        for (index, bar) in bars.enumerated() {
            let point = CGPoint(x: (Double(index) + 0.5) / 4.0, y: 0.5)
            let pngSample = try PsychoFrameTools.sampleFrameColor(in: decoded.input, at: point)
            #expect(abs(pngSample.sdrReferenceSRGB.rgb.x - bar.expected.x) < 0.03,
                    "\(pixelFormat) PNG bar \(index) R expected \(bar.expected.x), got \(pngSample.sdrReferenceSRGB.rgb.x)")
            #expect(abs(pngSample.sdrReferenceSRGB.rgb.y - bar.expected.y) < 0.03,
                    "\(pixelFormat) PNG bar \(index) G expected \(bar.expected.y), got \(pngSample.sdrReferenceSRGB.rgb.y)")
            #expect(abs(pngSample.sdrReferenceSRGB.rgb.z - bar.expected.z) < 0.03,
                    "\(pixelFormat) PNG bar \(index) B expected \(bar.expected.z), got \(pngSample.sdrReferenceSRGB.rgb.z)")
        }
    }

    // MARK: - Bug 2: Resized Crop-Rect Geometry After zscale

    @Test func zscaleDownscaleUncroppedFrameProducesValidCropForAllConsumers() async throws {
        // 320x180 uncropped source (explicit full-frame containerCropRect from DecodedInfo) scaled down to 160x90.
        let url = try ColorBarClip.write(width: 320, height: 180) { x, _ in
            x < 160 ? (63, 102, 240) : (32, 240, 118) // Left half Red, right half Blue
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let extractor = FrameExtractor(configuration: .init(source: .file(url)))
        let outputSize = VideoSize(width: 160, height: 90)
        let request = FrameExtractionRequest(
            target: .frameIndex(0),
            output: ZScaleOutputOptions(size: outputSize, kernel: .point, dither: .none, pixelFormat: "gbrp16le")
        )
        let result = try #require(try await extractor.extractBatch([request]).first)
        #expect(result.frame.codedSize == outputSize)
        // Original container geometry is preserved in provenance.
        #expect(result.provenance.color.container?.containerCropRect == VideoCropRect(x: 0, y: 0, width: 320, height: 180))
        // Effective crop on the resized frame stays within 160x90.
        if let effectiveCrop = result.frame.containerCropRect {
            #expect(effectiveCrop == VideoCropRect(x: 0, y: 0, width: 160, height: 90))
        }

        // HDRColorSampler must not throw PixelBufferError.invalidDimensions and must sample exact halves.
        let left = try PsychoFrameTools.sampleFrameColor(in: result.frame, at: CGPoint(x: 0.25, y: 0.5))
        let right = try PsychoFrameTools.sampleFrameColor(in: result.frame, at: CGPoint(x: 0.75, y: 0.5))
        #expect(left.encodedRGB.x > 0.98 && left.encodedRGB.y < 0.02 && left.encodedRGB.z < 0.02)
        #expect(right.encodedRGB.x < 0.02 && right.encodedRGB.y < 0.02 && right.encodedRGB.z > 0.98)

        // HDRStillExporter must succeed with resized dimensions.
        let still = try PsychoFrameTools.encodeStillPNG(
            result.frame,
            options: .init(configuration: Self.stillConfig, mode: .sdrToneMapped(targetPeakNits: 100, bitDepth: .bit8))
        )
        #expect(still.width == 160 && still.height == 90)

        // VideoScopes must succeed without invalidDimensions.
        let scopes = try await PsychoFrameTools.computeVideoScopes(
            for: result.frame,
            request: .init(kinds: [.pixelProbe, .histogram], point: CGPoint(x: 0.25, y: 0.5)),
            configuration: Self.stillConfig
        )
        let probe = try #require(scopes.pixelProbe)
        #expect(probe.normalizedRGB.x > 0.98 && probe.normalizedRGB.z < 0.02)
    }

    @Test func zscaleDownscaleCroppedFrameScalesCropProportionally() async throws {
        // 320x180 source with Matroska container crop: left=32, right=32, top=20, bottom=20 -> active 256x140.
        // Outside crop is Red (63, 102, 240); inside active region is Green (173, 42, 26).
        let cropInsets = (top: 20, bottom: 20, left: 32, right: 32)
        let url = try ColorBarClip.write(width: 320, height: 180, crop: cropInsets) { x, y in
            let inActive = x >= 32 && x < 288 && y >= 20 && y < 160
            return inActive ? (173, 42, 26) : (63, 102, 240)
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let extractor = FrameExtractor(configuration: .init(source: .file(url)))
        let outputSize = VideoSize(width: 160, height: 90)
        let request = FrameExtractionRequest(
            target: .frameIndex(0),
            output: ZScaleOutputOptions(size: outputSize, kernel: .point, dither: .none, pixelFormat: "gbrp16le")
        )
        let result = try #require(try await extractor.extractBatch([request]).first)
        #expect(result.frame.codedSize == outputSize)
        #expect(result.provenance.color.container?.containerCropRect == VideoCropRect(x: 32, y: 20, width: 256, height: 140))
        #expect(result.frame.containerCropRect == VideoCropRect(x: 16, y: 10, width: 128, height: 70))

        // Sampling near the top-left of the active region (normalized 0.05, 0.05) must land inside the green interior,
        // NOT the cropped-out red letterbox/pillarbox border.
        let corner = try PsychoFrameTools.sampleFrameColor(in: result.frame, at: CGPoint(x: 0.05, y: 0.05))
        #expect(corner.encodedRGB.x < 0.02 && corner.encodedRGB.y > 0.98 && corner.encodedRGB.z < 0.02)

        // HDRStillExporter exports the cropped 128x70 active region only (all green, zero red border).
        let still = try PsychoFrameTools.encodeStillPNG(
            result.frame,
            options: .init(configuration: Self.stillConfig, mode: .sdrToneMapped(targetPeakNits: 100, bitDepth: .bit8))
        )
        #expect(still.width == 128 && still.height == 70)
        let decoded = try PsychoFrameTools.decodeStillImage(from: still.pngData)
        let pngCorner = try PsychoFrameTools.sampleFrameColor(in: decoded.input, at: CGPoint(x: 0.05, y: 0.05))
        #expect(pngCorner.sdrReferenceSRGB.rgb.x < 0.03 && pngCorner.sdrReferenceSRGB.rgb.y > 0.97 && pngCorner.sdrReferenceSRGB.rgb.z < 0.03)

        // VideoScopes measures only the active 128x70 interior (all green, mean red near 0, mean green near 1).
        let scopes = try await PsychoFrameTools.computeVideoScopes(
            for: result.frame,
            request: .init(kinds: [.pixelProbe, .histogram], point: CGPoint(x: 0.05, y: 0.05)),
            configuration: Self.stillConfig
        )
        let hist = try #require(scopes.histogram)
        #expect(hist.red.mean < 0.02 && hist.green.mean > 0.98 && hist.blue.mean < 0.02)

        // FrameMetrics with normalized ROI resolves cleanly against the scaled crop rect.
        let roi = RegionOfInterest.normalized(CGRect(x: 0, y: 0, width: 1, height: 1))
        let metrics = try PsychoFrameTools.compareFrames(result.frame, result.frame, domain: .normalizedRGB, regionOfInterest: roi)
        #expect(metrics.resolvedROIPixelRect == CGRect(x: 16, y: 10, width: 128, height: 70))
        #expect(metrics.psnr == .infinity && metrics.ssim == 1)
    }

    // MARK: - Bug 3: Single Limited-to-Full Expansion on zscale YCbCr -> RGB

    @Test func limitedRangeYCbCrThroughZScaleRGBDoesNotDoubleExpand() async throws {
        // 4 vertical bars across 64x64:
        // 0: Limited black (Y=16, Cb=128, Cr=128) -> exact 0.0
        // 1: Limited mid-gray (Y=126, Cb=128, Cr=128) -> exact 110/219 = 0.502283...
        // 2: Limited white (Y=235, Cb=128, Cr=128) -> exact 1.0
        // 3: Saturated interior color (Y=92, Cb=146, Cr=192) -> analytical BT.709 RGB
        let kr = 0.2126
        let kg = 0.7152
        let kb = 0.0722
        func analyticalBT709(y: Int, cb: Int, cr: Int) -> SIMD3<Double> {
            let vy = Double(y - 16) / 219.0
            let vcb = Double(cb - 128) / 224.0
            let vcr = Double(cr - 128) / 224.0
            let r = vy + 2.0 * (1.0 - kr) * vcr
            let b = vy + 2.0 * (1.0 - kb) * vcb
            let g = (vy - kr * r - kb * b) / kg
            return SIMD3(r, g, b)
        }
        let samples: [(y: Int, cb: Int, cr: Int)] = [
            (16, 128, 128),
            (126, 128, 128),
            (235, 128, 128),
            (92, 146, 192)
        ]
        let url = try ColorBarClip.write(width: 64, height: 64) { x, _ in
            let bar = samples[min(3, x / 16)]
            return (bar.y, bar.cb, bar.cr)
        }
        defer { try? FileManager.default.removeItem(at: url) }

        let extractor = FrameExtractor(configuration: .init(source: .file(url)))
        let request = FrameExtractionRequest(
            target: .frameIndex(0),
            output: ZScaleOutputOptions(kernel: .point, dither: .none, pixelFormat: "gbrp16le")
        )
        let result = try #require(try await extractor.extractBatch([request]).first)

        // Original container metadata remains limited-range BT.709; effective metadata is refreshed to full-range RGB.
        #expect(result.provenance.color.container?.range == .limited)
        #expect(result.provenance.color.container?.yCbCrMatrix == "bt709")
        #expect(result.frame.colorProvenance.effective.range == .full)
        #expect(result.frame.colorProvenance.effective.yCbCrMatrix == "rgb")
        #expect(result.frame.colorProvenance.effective.bitDepth == 16)

        // Verify HDRColorSampler matches single-expansion analytical BT.709 RGB tightly.
        for (index, bar) in samples.enumerated() {
            let expected = analyticalBT709(y: bar.y, cb: bar.cb, cr: bar.cr)
            let point = CGPoint(x: (Double(index) + 0.5) / 4.0, y: 0.5)
            let sampled = try PsychoFrameTools.sampleFrameColor(in: result.frame, at: point)
            #expect(!sampled.isClipped, "Bar \(index) should not clip under single range expansion")
            #expect(abs(sampled.encodedRGB.x - expected.x) < 0.002,
                    "Bar \(index) R expected \(expected.x), got \(sampled.encodedRGB.x)")
            #expect(abs(sampled.encodedRGB.y - expected.y) < 0.002,
                    "Bar \(index) G expected \(expected.y), got \(sampled.encodedRGB.y)")
            #expect(abs(sampled.encodedRGB.z - expected.z) < 0.002,
                    "Bar \(index) B expected \(expected.z), got \(sampled.encodedRGB.z)")
        }

        // Verify HDRStillExporter matches HDRColorSampler and preserves black = 0, white = 1, mid-gray unshifted.
        let exported = try PsychoFrameTools.encodeStillPNG(
            result.frame,
            options: .init(configuration: Self.stillConfig, mode: .sdrToneMapped(targetPeakNits: 100, bitDepth: .bit16))
        )
        let decoded = try PsychoFrameTools.decodeStillImage(from: exported.pngData)
        for index in 0..<samples.count {
            let point = CGPoint(x: (Double(index) + 0.5) / 4.0, y: 0.5)
            let direct = try PsychoFrameTools.sampleFrameColor(in: result.frame, at: point)
            let png = try PsychoFrameTools.sampleFrameColor(in: decoded.input, at: point)
            #expect(abs(png.sdrReferenceSRGB.rgb.x - direct.sdrReferenceSRGB.rgb.x) < 0.002)
            #expect(abs(png.sdrReferenceSRGB.rgb.y - direct.sdrReferenceSRGB.rgb.y) < 0.002)
            #expect(abs(png.sdrReferenceSRGB.rgb.z - direct.sdrReferenceSRGB.rgb.z) < 0.002)
        }
        let blackPNG = try PsychoFrameTools.sampleFrameColor(in: decoded.input, at: CGPoint(x: 0.125, y: 0.5))
        let whitePNG = try PsychoFrameTools.sampleFrameColor(in: decoded.input, at: CGPoint(x: 0.625, y: 0.5))
        #expect(blackPNG.sdrReferenceSRGB.rgb.x < 0.001)
        #expect(whitePNG.sdrReferenceSRGB.rgb.x > 0.999)

        // VideoScopes must also reflect single-expanded black = 0, white = 1, and zero clipped samples.
        let scopes = try await PsychoFrameTools.computeVideoScopes(
            for: result.frame,
            request: .init(kinds: [.pixelProbe, .histogram], point: CGPoint(x: 0.375, y: 0.5)),
            configuration: Self.stillConfig
        )
        let probe = try #require(scopes.pixelProbe)
        let expectedGray = Double(126 - 16) / 219.0
        #expect(abs(probe.normalizedRGB.x - expectedGray) < 0.002)
        let hist = try #require(scopes.histogram)
        #expect(abs(hist.red.minimum - 0.0) < 0.002 && abs(hist.red.maximum - 1.0) < 0.002)
        #expect(hist.red.clippedPixels == 0 && hist.green.clippedPixels == 0 && hist.blue.clippedPixels == 0)
    }
}

// Lossless H.264 I_PCM Matroska fixture supporting arbitrary even dimensions, full Y/Cb/Cr control,
// BT.709 limited-range color signaling, and optional Matroska PixelCrop frame-cropping side data.
private enum ColorBarClip {
    static func write(
        width: Int,
        height: Int,
        crop: (top: Int, bottom: Int, left: Int, right: Int)? = nil,
        pixel: (Int, Int) -> (y: Int, cb: Int, cr: Int)
    ) throws -> URL {
        let mbWidth = (width + 15) / 16
        let mbHeight = (height + 15) / 16
        let cropRight = (mbWidth * 16 - width) / 2
        let cropBottom = (mbHeight * 16 - height) / 2

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mkv")
        var storage: UnsafeMutablePointer<AVFormatContext>?
        try #require(avformat_alloc_output_context2(&storage, nil, "matroska", url.path) >= 0)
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
        stream.pointee.time_base = AVRational(num: 1, den: 24)
        stream.pointee.avg_frame_rate = AVRational(num: 24, den: 1)

        let parameters = try #require(stream.pointee.codecpar)
        parameters.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        parameters.pointee.codec_id = AV_CODEC_ID_H264
        parameters.pointee.width = Int32(width)
        parameters.pointee.height = Int32(height)
        parameters.pointee.color_primaries = AVCOL_PRI_BT709
        parameters.pointee.color_trc = AVCOL_TRC_BT709
        parameters.pointee.color_space = AVCOL_SPC_BT709
        parameters.pointee.color_range = AVCOL_RANGE_MPEG

        if let crop {
            let side = try #require(av_packet_side_data_new(
                &parameters.pointee.coded_side_data,
                &parameters.pointee.nb_coded_side_data,
                AV_PKT_DATA_FRAME_CROPPING,
                16,
                0
            ))
            let values = [UInt32(crop.top), UInt32(crop.bottom), UInt32(crop.left), UInt32(crop.right)]
            for (index, value) in values.enumerated() {
                var le = value.littleEndian
                withUnsafeBytes(of: &le) { src in
                    let dst = UnsafeMutableRawBufferPointer(start: side.pointee.data.advanced(by: index * 4), count: 4)
                    dst.copyMemory(from: src)
                }
            }
        }

        let headers = parameterSets(mbWidth: mbWidth, mbHeight: mbHeight, cropRight: cropRight, cropBottom: cropBottom)
        let extra = try #require(av_mallocz(headers.count + Int(AV_INPUT_BUFFER_PADDING_SIZE)))
        headers.copyBytes(to: extra.assumingMemoryBound(to: UInt8.self), count: headers.count)
        parameters.pointee.extradata = extra.assumingMemoryBound(to: UInt8.self)
        parameters.pointee.extradata_size = Int32(headers.count)

        try #require(avio_open(&mux.pointee.pb, url.path, AVIO_FLAG_WRITE) >= 0)
        try #require(avformat_write_header(mux, nil) >= 0)

        let bytes = idrSlice(mbWidth: mbWidth, mbHeight: mbHeight, width: width, height: height, pixel: pixel)
        try #require(av_new_packet(sample, Int32(bytes.count)) >= 0)
        bytes.copyBytes(to: sample.pointee.data, count: bytes.count)
        sample.pointee.pts = 0
        sample.pointee.dts = 0
        sample.pointee.duration = 1
        sample.pointee.flags = AV_PKT_FLAG_KEY
        try #require(av_interleaved_write_frame(mux, sample) >= 0)
        try #require(av_write_trailer(mux) >= 0)
        success = true
        return url
    }

    private static func parameterSets(mbWidth: Int, mbHeight: Int, cropRight: Int, cropBottom: Int) -> Data {
        var sps = BitWriter()
        sps.put(100, 8) // High profile
        sps.put(0, 8)   // constraint flags
        sps.put(31, 8)  // level 3.1
        sps.ue(0)       // seq_parameter_set_id
        sps.ue(1)       // chroma_format_idc = 1 (4:2:0)
        sps.ue(0)       // bit_depth_luma_minus8
        sps.ue(0)       // bit_depth_chroma_minus8
        sps.put(0, 1)   // qpprime_y_zero_transform_bypass_flag
        sps.put(0, 1)   // seq_scaling_matrix_present_flag
        sps.ue(0)       // log2_max_frame_num_minus4
        sps.ue(2)       // pic_order_cnt_type = 2
        sps.ue(1)       // max_num_ref_frames
        sps.put(0, 1)   // gaps_in_frame_num_value_allowed_flag
        sps.ue(mbWidth - 1)
        sps.ue(mbHeight - 1)
        sps.put(1, 1)   // frame_mbs_only_flag = 1
        sps.put(1, 1)   // direct_8x8_inference_flag = 1
        if cropRight > 0 || cropBottom > 0 {
            sps.put(1, 1) // frame_cropping_flag = 1
            sps.ue(0)     // left
            sps.ue(cropRight)
            sps.ue(0)     // top
            sps.ue(cropBottom)
        } else {
            sps.put(0, 1) // frame_cropping_flag = 0
        }
        // vui_parameters_present_flag = 1 with BT.709 limited-range video_signal_type
        sps.put(1, 1) // vui_parameters_present_flag
        sps.put(0, 1) // aspect_ratio_info_present_flag
        sps.put(0, 1) // overscan_info_present_flag
        sps.put(1, 1) // video_signal_type_present_flag
        sps.put(5, 3) // video_format = unspecified
        sps.put(0, 1) // video_full_range_flag = 0 (limited)
        sps.put(1, 1) // colour_description_present_flag
        sps.put(1, 8) // colour_primaries = 1 (BT.709)
        sps.put(1, 8) // transfer_characteristics = 1 (BT.709)
        sps.put(1, 8) // matrix_coefficients = 1 (BT.709)
        sps.put(0, 1) // chroma_loc_info_present_flag
        sps.put(0, 1) // timing_info_present_flag
        sps.put(0, 1) // nal_hrd_parameters_present_flag
        sps.put(0, 1) // vcl_hrd_parameters_present_flag
        sps.put(0, 1) // pic_struct_present_flag
        sps.put(0, 1) // bitstream_restriction_flag

        var pps = BitWriter()
        pps.put(12, 4)
        pps.put(7, 3)
        pps.put(0, 3)
        pps.put(60, 6)
        return sps.nal(0x67) + pps.nal(0x68)
    }

    private static func idrSlice(
        mbWidth: Int,
        mbHeight: Int,
        width: Int,
        height: Int,
        pixel: (Int, Int) -> (y: Int, cb: Int, cr: Int)
    ) -> Data {
        var bits = BitWriter()
        bits.ue(0)       // first_mb_in_slice
        bits.ue(2)       // slice_type = I
        bits.ue(0)       // pic_parameter_set_id
        bits.put(0, 4)   // frame_num
        bits.ue(0)       // idr_pic_id
        bits.put(0, 2)   // dec_ref_pic_marking
        bits.ue(0)       // slice_qp_delta
        bits.ue(1)       // disable_deblocking_filter_idc = 1
        for mbY in 0..<mbHeight {
            for mbX in 0..<mbWidth {
                bits.ue(25) // I_PCM in I-slice
                bits.align()
                for dy in 0..<16 {
                    for dx in 0..<16 {
                        let px = min(width - 1, mbX * 16 + dx)
                        let py = min(height - 1, mbY * 16 + dy)
                        bits.put(pixel(px, py).y, 8)
                    }
                }
                for dy in 0..<8 {
                    for dx in 0..<8 {
                        let px = min(width - 1, mbX * 16 + dx * 2)
                        let py = min(height - 1, mbY * 16 + dy * 2)
                        bits.put(pixel(px, py).cb, 8)
                    }
                }
                for dy in 0..<8 {
                    for dx in 0..<8 {
                        let px = min(width - 1, mbX * 16 + dx * 2)
                        let py = min(height - 1, mbY * 16 + dy * 2)
                        bits.put(pixel(px, py).cr, 8)
                    }
                }
            }
        }
        return bits.nal(0x65)
    }

    private struct BitWriter {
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
