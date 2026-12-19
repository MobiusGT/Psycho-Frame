import CReelDeps
import PsychoFrame
import Testing

struct DepsFilterCapabilitiesTests {
    @Test func filtersMatchLinkedFlavor() {
        let shared = [
            "zscale", "bwdif", "setpts", "detelecine", "fieldmatch", "decimate", "split",
            "fps", "dejudder", "format", "scale", "crop", "aresample",
            "buffer", "buffersink", "abuffer", "abuffersink"
        ]
        for name in shared {
            #expect(avfilter_get_by_name(name) != nil, "Missing filter \(name)")
        }
        let hasPullup = avfilter_get_by_name("pullup") != nil
        #expect(hasPullup == (PsychoFrame.buildFlavor == .gpl))
        #expect(avfilter_get_by_name("mpdecimate") == nil)
    }

    @Test func bitmapSubtitlesAndStandaloneSUP() {
        #expect(avcodec_find_decoder(AV_CODEC_ID_HDMV_PGS_SUBTITLE) != nil)
        #expect(avcodec_find_decoder(AV_CODEC_ID_DVD_SUBTITLE) != nil)
        #expect(av_find_input_format("sup") != nil)
    }

    @Test func zscaleConvertsTenBitVideoToPlanarRGB() throws {
        let filters = "zscale=w=32:h=32:filter=spline36:dither=error_diffusion:matrixin=bt709,format=gbrp"
        try withFirstOutput(filters, frameCount: 1) { frame in
            #expect(frame.width == 32)
            #expect(frame.height == 32)
            #expect(frame.format == AV_PIX_FMT_GBRP.rawValue)
            for plane in [frame.data.0, frame.data.1, frame.data.2] {
                let pixels = try #require(plane)
                #expect(pixels[0] > 0)
            }
        }
    }

    @Test func fieldmatchPreservesTenBitCleanSource() throws {
        let filters = "split[analysis][clean];[analysis]scale,format=yuv420p[main];[main][clean]fieldmatch=ppsrc=1"
        // fieldmatch needs lookahead. Leave its output unconstrained to detect truncation.
        try withFirstOutput(filters, frameCount: 3) { frame in
            try #require(frame.format == AV_PIX_FMT_YUV420P10LE.rawValue)
            try #require(frame.width == 16 && frame.height == 16)
            let luma = try #require(frame.data.0)
            for row in 0..<16 {
                let start = luma.advanced(by: row * Int(frame.linesize.0))
                let samples = UnsafeRawPointer(start).assumingMemoryBound(to: UInt16.self)
                #expect(samples[0] == 513)
                #expect(samples[15] == 513)
            }
        }
    }

    private func withFirstOutput(
        _ filters: String, frameCount: Int, check: (AVFrame) throws -> Void
    ) throws {
        var graph = avfilter_graph_alloc()
        defer { avfilter_graph_free(&graph) }
        let context = try #require(graph)
        // Any bit-depth conversion must be explicit in the graph.
        avfilter_graph_set_auto_convert(context, UInt32(truncatingIfNeeded: AVFILTER_AUTO_CONVERT_NONE))
        let source = "buffer@input=video_size=16x16:pix_fmt=yuv420p10le:time_base=1/25:pixel_aspect=1/1:frame_rate=25/1"
        let description = "\(source),\(filters),buffersink@output"
        var inputs: UnsafeMutablePointer<AVFilterInOut>?
        var outputs: UnsafeMutablePointer<AVFilterInOut>?
        defer {
            avfilter_inout_free(&inputs)
            avfilter_inout_free(&outputs)
        }
        let result = avfilter_graph_parse2(context, description, &inputs, &outputs)
        try #require(result >= 0)
        try #require(inputs == nil && outputs == nil)
        try #require(avfilter_graph_config(context, nil) >= 0)
        let input = try #require(avfilter_graph_get_filter(context, "buffer@input"))
        let output = try #require(avfilter_graph_get_filter(context, "buffersink@output"))

        var storage = av_frame_alloc()
        defer { av_frame_free(&storage) }
        let frame = try #require(storage)
        for index in 0..<frameCount {
            try fillTenBitFrame(frame, pts: Int64(index))
            // On success the source takes the buffers and resets the frame for reuse.
            try #require(av_buffersrc_add_frame(input, frame) >= 0)
        }
        try #require(av_buffersink_get_frame(output, frame) >= 0)
        try check(frame.pointee)
    }

    private func fillTenBitFrame(_ frame: UnsafeMutablePointer<AVFrame>, pts: Int64) throws {
        frame.pointee.width = 16
        frame.pointee.height = 16
        frame.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
        frame.pointee.pts = pts
        try #require(av_frame_get_buffer(frame, 0) >= 0)
        let data = frame.pointee.data
        let stride = frame.pointee.linesize
        // Neutral chroma and a luma value whose low bit cannot survive 8-bit analysis.
        let planes = [
            (data.0, stride.0, 16, 513),
            (data.1, stride.1, 8, 512),
            (data.2, stride.2, 8, 512)
        ]
        for (plane, pitch, size, value) in planes {
            let base = try #require(plane)
            for row in 0..<size {
                let start = base.advanced(by: row * Int(pitch))
                UnsafeMutableRawPointer(start).initializeMemory(as: UInt16.self, repeating: UInt16(value), count: size)
            }
        }
    }
}
