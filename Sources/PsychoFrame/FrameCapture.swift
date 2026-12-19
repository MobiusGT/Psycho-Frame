import CoreGraphics
import CoreMedia
import CoreVideo
import CReelDeps
import Foundation
import ReelCore
import ReelEngine

package protocol SubtitleFrameCompositor: Sendable {
    func composite(_ image: CGImage, at time: RationalTime, packets: [Packet]) async throws -> CGImage
}

extension PsychoFrameController {
    /// Decodes the frame at `milliseconds` on the normalized timeline into an 8-bit image without
    /// moving the clock (requires ``PsychoFrameCapability/offClockFrameCapture``). HDR frames are
    /// tone-mapped to sRGB, SDR frames keep their tagged color space, and `includeSubtitles`
    /// composites the visible subtitles at that time. ``PsychoFrameController/hdrOutputEnabled`` does not apply.
    public func captureFrame(atMs milliseconds: Double, includeSubtitles: Bool = false) async throws -> CGImage {
        try await captureFrame(at: .init(milliseconds: milliseconds), includeSubtitles: includeSubtitles)
    }

    /// Decodes the frame at an exact ``RationalTime`` without moving the clock. See ``captureFrame(atMs:includeSubtitles:)``.
    public func captureFrame(at time: RationalTime, includeSubtitles: Bool = false) async throws -> CGImage {
        try requireCapability(.offClockFrameCapture)
        guard let mediaInfo else { throw EngineError.notOpen }
        if includeSubtitles { syncSubtitleCompositor() }
        let compositor = includeSubtitles ? subtitleCompositor : nil
        let source = activeSource ?? .file(mediaInfo.url)
        guard time.cmTime.isNumeric, time.cmTime >= .zero, let position = MediaTime(time.cmTime) else {
            throw TimelineError.invalidArgument
        }
        let stream = includeSubtitles && embeddedSubtitlesVisible ? selectedSubtitleTrackID : nil
        let origin = max(.zero, MediaTime(clock.origin) ?? .zero)
        let player = engine
        let revision = subtitleSelectionRevision
        let (image, packets) = try await PsychoFrameTools.withReader(source, dvdCSSLibraryPath: configuration.dvdCSSLibraryPath) {
            [viewportDisplayPolicy, colorOverride] reader -> (CGImage, [Packet]) in
            let decoder = try OfflineVideoReader(reader, keyframesOnly: false)
            let image = try decoder.image(at: time.cmTime, policy: viewportDisplayPolicy, override: colorOverride).image
            let packets = try stream.map {
                try EmbeddedSubtitleTrack.window(in: reader, stream: $0, at: position + origin, origin: origin)
            } ?? []
            return (image, packets)
        }
        guard engine === player, stream == nil || revision == subtitleSelectionRevision else { throw CancellationError() }
        return try await compositor?.composite(image, at: time, packets: packets) ?? image
    }
}

extension PsychoFrameTools {
    /// Decodes one frame of `source` into an 8-bit image with the given geometry and color override,
    /// without a controller. HDR frames are tone-mapped to sRGB.
    public static func captureFrame(
        from source: MediaSource, at time: RationalTime,
        displayPolicy: ViewportDisplayPolicy = .default, colorOverride: ColorOverride? = nil
    ) async throws -> CGImage {
        try await captureFrame(
            from: source, at: time, displayPolicy: displayPolicy, colorOverride: colorOverride, dvdCSSLibraryPath: nil
        )
    }

    static func captureFrame(
        from source: MediaSource, at time: RationalTime,
        displayPolicy: ViewportDisplayPolicy, colorOverride: ColorOverride?, dvdCSSLibraryPath: URL?
    ) async throws -> CGImage {
        guard time.cmTime.isNumeric, time.cmTime >= .zero else { throw TimelineError.invalidArgument }
        return try await withReader(source, dvdCSSLibraryPath: dvdCSSLibraryPath) { reader in
            let decoder = try OfflineVideoReader(reader, keyframesOnly: false)
            return try decoder.image(at: time.cmTime, policy: displayPolicy, override: colorOverride).image
        }
    }
}

/// Confined to one capture job or thumbnail cursor. Neither the live demuxer nor its cache is shared.
final class OfflineVideoReader {
    let reader: ReelEngine.MediaSource
    let stream: UnsafeMutablePointer<AVStream>
    let context: UnsafeMutablePointer<AVCodecContext>
    let base: Rational
    let origin: Int64
    let video: VideoParameters
    let keyframesOnly: Bool

    init(_ reader: ReelEngine.MediaSource, keyframesOnly: Bool, grain: AV1FilmGrainPolicy? = nil) throws {
        guard let index = reader.videoStreamIndex, let stream = reader.stream(index),
              let video = reader.streamInfo(index, video: nil)?.video,
              let codec = grain != nil && stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_AV1
                ? avcodec_find_decoder_by_name("libdav1d") : avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id),
              let context = avcodec_alloc_context3(codec) else { throw EngineError.noPlayableStream }
        do {
            try FFmpegError.check(avcodec_parameters_to_context(context, stream.pointee.codecpar), "video parameters")
            context.pointee.pkt_timebase = stream.pointee.time_base
            context.pointee.thread_count = 1
            if keyframesOnly { context.pointee.skip_frame = AVDISCARD_NONKEY }
            if let grain, codec.pointee.id == AV_CODEC_ID_AV1 {
                // Explicit filmgrain selects dav1d synthesis independently of parameter export.
                // Its default without export is on. Export also gives per-picture evidence.
                context.pointee.export_side_data |= AV_CODEC_EXPORT_DATA_FILM_GRAIN
                guard av_opt_set_int(context.pointee.priv_data, "filmgrain", grain == .bypass ? 0 : 1, 0) >= 0 else {
                    throw FrameExtractionError.unavailable("libdav1d filmgrain")
                }
            }
            try FFmpegError.check(avcodec_open2(context, codec, nil), "offline decoder")
        } catch {
            var owned = Optional(context)
            avcodec_free_context(&owned)
            throw error
        }
        self.reader = reader
        self.stream = stream
        self.context = context
        self.keyframesOnly = keyframesOnly
        self.video = video
        base = Rational(stream.pointee.time_base.num, stream.pointee.time_base.den)
        origin = stream.pointee.start_time == reel_av_nopts() ? 0 : stream.pointee.start_time
    }

    deinit {
        var owned = Optional(context)
        avcodec_free_context(&owned)
    }

    var duration: Double {
        if stream.pointee.duration > 0 {
            return RationalTime(rawPTS: stream.pointee.duration, timebase: base).cmTime.seconds
        }
        let span = reader.duration?.seconds ?? 0
        let start = reader.startTime?.seconds ?? 0
        return reader.formatName.contains("matroska") && start > 0 && span > start ? span - start : span
    }

    func image(at time: CMTime, policy: ViewportDisplayPolicy = .default, override: ColorOverride? = nil,
               maxDimension: Int? = nil) throws -> (image: CGImage, time: RationalTime) {
        let target = RationalTime(rawPTS: origin, timebase: base).rawCMTime + time
        guard let position = MediaTime(target), reader.formatContext != nil else { throw TimelineError.invalidArgument }
        try reader.seek(toKeyframe: position)
        avcodec_flush_buffers(context)
        var packet = av_packet_alloc()
        var decoded = av_frame_alloc()
        var selected = av_frame_alloc()
        defer {
            av_packet_free(&packet)
            av_frame_free(&decoded)
            av_frame_free(&selected)
        }
        guard let packet, let decoded, let selected else { throw EngineError.decoderFailed("Offline frame allocation") }
        var stamp: RationalTime?
        packets: while true {
            try Task.checkCancellation()
            let status = try reader.readFrame(into: packet)
            let eof = status == reel_averror_eof()
            defer { av_packet_unref(packet) }
            if !eof {
                try FFmpegError.check(status, "read video packet")
                guard packet.pointee.stream_index == stream.pointee.index else { continue }
                if keyframesOnly, packet.pointee.flags & AV_PKT_FLAG_KEY == 0 { continue }
            }
            try FFmpegError.check(avcodec_send_packet(context, eof ? nil : packet), "send video packet")
            while true {
                let received = avcodec_receive_frame(context, decoded)
                if received == reel_averror_eagain() || received == reel_averror_eof() { break }
                try FFmpegError.check(received, "decode video frame")
                let raw = decoded.pointee.best_effort_timestamp
                let pts = RationalTime(rawPTS: raw == reel_av_nopts() ? origin : raw, startPTS: origin, timebase: base)
                if pts.cmTime > time, stamp != nil { break packets }
                av_frame_unref(selected)
                av_frame_move_ref(selected, decoded)
                stamp = pts
                if keyframesOnly || pts.cmTime >= time { break packets }
            }
            if eof { break }
        }
        guard let stamp else { throw EngineError.decoderFailed("No picture at requested time") }
        try Task.checkCancellation()
        return (try render(selected, policy: policy, override: override, maxDimension: maxDimension), stamp)
    }

    private func render(_ frame: UnsafeMutablePointer<AVFrame>, policy: ViewportDisplayPolicy,
                        override: ColorOverride?, maxDimension: Int?) throws -> CGImage {
        guard let parameters = stream.pointee.codecpar else { throw EngineError.noPlayableStream }
        let tags = VideoColor(frame: frame).filling(from: VideoColor(codecParameters: parameters))
        let color = ColorMetadata(tags, chroma: frame.pointee.chroma_location, depth: video.bitDepth).applying(override)
        let crop = policy.cropMode == .mkvPixelCrop ? MediaProber.pixelCrop(parameters.pointee) : .zero
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        let contentWidth = width - crop.left - crop.right
        let contentHeight = height - crop.top - crop.bottom
        guard contentWidth > 0, contentHeight > 0 else { throw TimelineError.invalidArgument }
        let rawSAR = policy.aspectMode == .displayDAR ? video.pixelAspect ?? Rational(1, 1) : Rational(1, 1)
        let sar = rawSAR.num > 0 && rawSAR.den > 0 ? rawSAR : Rational(1, 1)
        let displayWidth = max(1, Int(av_rescale(Int64(contentWidth), Int64(sar.num), Int64(sar.den))))
        let scale = maxDimension.map { min(1, Double($0) / Double(max(displayWidth, contentHeight))) } ?? 1
        let outW = max(1, Int((Double(displayWidth) * scale).rounded()))
        let outH = max(1, Int((Double(contentHeight) * scale).rounded()))
        let flags = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let space = color.isHDRTransfer
            ? (CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB())
            : color.cgColorSpace(width: width, height: height)
        func bitmap(_ w: Int, _ h: Int) throws -> CGContext {
            guard let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: flags) else { throw EngineError.decoderFailed("Bitmap allocation") }
            return canvas
        }
        var image: CGImage
        if color.isHDRTransfer {
            image = try toneMappedHDRImage(frame, width: width, height: height, tags: tags, color: color)
        } else {
            // Scale directly into the destination when possible. Crop in RGB for odd chroma insets.
            let canvas = try bitmap(crop == .zero ? outW : width, crop == .zero ? outH : height)
            let filter = policy.scalingFilter == .nearest ? SWS_POINT : SWS_BILINEAR
            let format = AVPixelFormat(rawValue: frame.pointee.format)
            guard let sws = sws_getContext(frame.pointee.width, frame.pointee.height, format,
                                           Int32(canvas.width), Int32(canvas.height), AV_PIX_FMT_BGRA,
                                           Int32(filter.rawValue), nil, nil, nil) else {
                throw EngineError.decoderFailed("Offline color conversion")
            }
            defer { sws_freeContext(sws) }
            if let coefficients = sws_getCoefficients(color.swsColorspace(width: width, height: height)) {
                // Non-YUV inputs (e.g., RGB/BGRA/PAL8) return -1 from sws_setColorspaceDetails.
                _ = sws_setColorspaceDetails(sws, coefficients, color.range == .full ? 1 : 0,
                                             coefficients, 1, 0, 1 << 16, 1 << 16)
            }
            let data = frame.pointee.data
            let lines = frame.pointee.linesize
            let planes: [UnsafePointer<UInt8>?] = [data.0, data.1, data.2, data.3].map { $0.map { UnsafePointer($0) } }
            var dst: [UnsafeMutablePointer<UInt8>?] = [canvas.data?.assumingMemoryBound(to: UInt8.self), nil, nil, nil]
            var stride: [Int32] = [Int32(canvas.bytesPerRow), 0, 0, 0]
            let scaled = sws_scale(sws, planes, [lines.0, lines.1, lines.2, lines.3], 0,
                                   frame.pointee.height, &dst, &stride)
            try FFmpegError.check(scaled, "convert frame")
            guard scaled > 0 else { throw EngineError.decoderFailed("sws_scale produced no rows") }
            guard let converted = canvas.makeImage() else { throw EngineError.decoderFailed("Missing offline image") }
            image = converted
        }
        if crop != .zero {
            let rect = CGRect(x: crop.left, y: crop.top, width: contentWidth, height: contentHeight)
            guard let cropped = image.cropping(to: rect) else { throw TimelineError.invalidArgument }
            image = cropped
        }
        if video.rotation == 0, image.width == outW, image.height == outH { return image }
        let quarter = video.rotation == 90 || video.rotation == 270
        let output = try bitmap(quarter ? outH : outW, quarter ? outW : outH)
        output.interpolationQuality = policy.scalingFilter == .nearest ? .none : .low
        output.translateBy(x: CGFloat(output.width) / 2, y: CGFloat(output.height) / 2)
        output.rotate(by: -CGFloat(video.rotation) * .pi / 180)
        output.draw(image, in: CGRect(x: -CGFloat(outW) / 2, y: -CGFloat(outH) / 2, width: CGFloat(outW), height: CGFloat(outH)))
        guard let result = output.makeImage() else { throw EngineError.decoderFailed("Display conversion") }
        return result
    }

    private func toneMappedHDRImage(
        _ frame: UnsafeMutablePointer<AVFrame>,
        width: Int,
        height: Int,
        tags: VideoColor,
        color: ColorMetadata
    ) throws -> CGImage {
        let cvFormat: OSType = color.range == .full
            ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: cvFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, cvFormat, attrs as CFDictionary, &created)
        guard status == kCVReturnSuccess, let buffer = created else {
            throw EngineError.decoderFailed("HDR buffer allocation")
        }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw EngineError.decoderFailed("HDR buffer lock")
        }
        let format = AVPixelFormat(rawValue: frame.pointee.format)
        guard let sws = sws_getContext(
            frame.pointee.width, frame.pointee.height, format,
            Int32(width), Int32(height), AV_PIX_FMT_P010LE,
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil
        ) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            throw EngineError.decoderFailed("HDR packing context")
        }
        defer { sws_freeContext(sws) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            throw EngineError.decoderFailed("HDR plane address")
        }
        let data = frame.pointee.data
        let lines = frame.pointee.linesize
        let src: [UnsafePointer<UInt8>?] = [data.0, data.1, data.2, data.3].map { $0.map { UnsafePointer($0) } }
        var dst: [UnsafeMutablePointer<UInt8>?] = [yBase, uvBase, nil, nil]
        var dstStride: [Int32] = [
            Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)),
            Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)),
            0, 0,
        ]
        let scaled = sws_scale(sws, src, [lines.0, lines.1, lines.2, lines.3], 0, frame.pointee.height, &dst, &dstStride)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try FFmpegError.check(scaled, "pack HDR frame")
        guard scaled > 0 else { throw EngineError.decoderFailed("HDR sws_scale produced no rows") }
        var effectiveTags = tags
        if color.transferFunction == "smpte2084" { effectiveTags.transfer = AVCOL_TRC_SMPTE2084 }
        else if color.transferFunction == "arib-std-b67" { effectiveTags.transfer = AVCOL_TRC_ARIB_STD_B67 }
        if color.primaries == "bt2020" { effectiveTags.primaries = AVCOL_PRI_BT2020 }
        if color.yCbCrMatrix == "bt2020nc" { effectiveTags.matrix = AVCOL_SPC_BT2020_NCL }
        effectiveTags.range = color.range == .full ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG
        effectiveTags.attach(to: buffer, width: width, height: height)
        return try HDRToneMapper.sdrImage(buffer)
    }
}
