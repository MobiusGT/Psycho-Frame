import CReelDeps
import Foundation
import ReelCore
import ReelEngine

/// Stateless tools that work on a ``MediaSource`` without a controller: probing, packet indexing,
/// captures, thumbnails, waveform peaks, DVD and Blu-ray catalogs, and lossless exports.
/// Each call opens its own reader and supports task cancellation.
public enum PsychoFrameTools {
    /// Each job owns its demuxer, including its blocking I/O interrupt callback.
    @concurrent
    static func withReader<Result: Sendable>(
        _ source: MediaSource,
        dvdCSSLibraryPath: URL? = nil,
        _ body: @Sendable (ReelEngine.MediaSource) throws -> Result
    ) async throws -> Result {
        let interrupt = ReadInterrupt()
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let reader = try source.openEngineReader(
                    interrupt: interrupt,
                    trackLog: false,
                    dvdCSSLibraryPath: dvdCSSLibraryPath
                )
                let result = try body(reader)
                try Task.checkCancellation()
                return result
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            interrupt.abort()
        }
    }

    /// Reads container and stream headers of `source` without decoding the whole file.
    public static func probe(_ source: MediaSource) async throws -> MediaProbeResult {
        try await MediaProber.probe(source)
    }
}

/// Header probing used by ``PsychoFrameTools/probe(_:)``.
public enum MediaProber {
    /// Each probe owns a format context and interrupt for the duration of this call.
    @concurrent
    public static func probe(_ source: MediaSource) async throws -> MediaProbeResult {
        try await PsychoFrameTools.withReader(source) { try inspect($0) }
    }

    private static func inspect(_ reader: ReelEngine.MediaSource) throws -> MediaProbeResult {
        let subtitle = reader.formatName == "sup" ? (0..<reader.streamCount).first {
            reader.stream($0)?.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE
        } : nil
        guard let index = reader.videoStreamIndex ?? reader.audioStreamIndex ?? subtitle,
              let streamPointer = reader.stream(index),
              let primary = reader.streamInfo(index, video: nil) else { throw EngineError.noPlayableStream }
        let stream = streamPointer.pointee
        let streams = try (0..<reader.streamCount).compactMap { index in
            try Task.checkCancellation()
            return reader.streamInfo(index, video: nil)
        }
        let video = primary.video
        let parameters = stream.codecpar.pointee
        let base = primary.timeBase
        let start = stream.start_time == reel_av_nopts() ? nil : stream.start_time
        let duration = stream.duration > 0
            ? RationalTime(rawPTS: stream.duration, timebase: base)
            : containerDuration(reader)
        let crop = pixelCrop(parameters)
        let geometry = video.map { Geometry($0, crop: crop) }
        let dolbyVision = video != nil ? DolbyVisionProbe.config(of: streamPointer) : nil
        let probedFrame = try video.map { video in
            try videoColorAndFieldOrder(
                reader,
                parameters: stream.codecpar,
                depth: video.bitDepth,
                dolbyVision: dolbyVision
            )
        }
        let fieldOrder = probedFrame?.fieldOrder ?? (video != nil ? FieldOrder(parameters.field_order) : .progressive)
        return MediaProbeResult(
            formatName: reader.formatName, streamIndex: index,
            codedSize: video.map { VideoSize(width: $0.width, height: $0.height) },
            displaySize: geometry?.display, sampleAspectRatio: geometry?.sar, displayAspectRatio: geometry?.dar,
            pixelCrop: crop, timebase: base, nominalFrameRate: ratio(stream.r_frame_rate),
            averageFrameRate: ratio(stream.avg_frame_rate),
            startTime: start.map { RationalTime(rawPTS: $0, startPTS: $0, timebase: base) },
            duration: duration, estimatedFrameCount: video.flatMap { frameCount(stream, duration: duration, rate: $0.frameRate) },
            codecName: primary.codec,
            pixelFormat: video.flatMap { _ in av_get_pix_fmt_name(AVPixelFormat(rawValue: parameters.format)).map { String(cString: $0) } },
            bitDepth: video?.bitDepth, color: probedFrame?.color, dolbyVision: dolbyVision,
            fieldOrder: fieldOrder,
            chapters: try chapters(reader),
            audioTracks: streams.filter { $0.kind == .audio }.map(MediaTrack.init),
            subtitleTracks: streams.filter { $0.kind == .subtitle }.map(MediaTrack.init)
        )
    }

    private static func ratio(_ value: AVRational) -> Rational? {
        value.num > 0 && value.den > 0 ? Rational(value.num, value.den) : nil
    }

    private static func containerDuration(_ reader: ReelEngine.MediaSource) -> RationalTime? {
        guard var duration = reader.duration else { return nil }
        // Matroska's Segment Duration includes a positive initial timestamp. MPEG-TS reports a span.
        if reader.formatName.contains("matroska"), let start = reader.startTime, start > .zero, start < duration {
            duration -= start
        }
        return RationalTime(rawPTS: duration.microseconds, timebase: Rational(1, reel_av_time_base()))
    }

    private static func frameCount(_ stream: AVStream, duration: RationalTime?, rate: Rational?) -> Int64? {
        if stream.nb_frames > 0 { return stream.nb_frames }
        guard let duration, let rate, rate.num > 0, rate.den > 0 else { return nil }
        let base = duration.timebase
        guard base.num > 0, base.den > 0 else { return nil }
        let frames = av_rescale_q(duration.rawPTS, AVRational(num: base.num, den: base.den), AVRational(num: rate.den, den: rate.num))
        return frames > 0 ? frames : nil
    }

    private static func videoColorAndFieldOrder(
        _ reader: ReelEngine.MediaSource,
        parameters: UnsafePointer<AVCodecParameters>,
        depth: Int,
        dolbyVision: DolbyVisionConfig?
    ) throws -> (color: ColorMetadata, fieldOrder: FieldOrder) {
        var color = VideoColor(codecParameters: parameters)
        var fieldOrder = FieldOrder(parameters.pointee.field_order)
        let needsHDRStaticProbe = color.isHDR && (color.masteringDisplay == nil || color.contentLightLevel == nil)
        let needsFieldProbe = parameters.pointee.field_order == AV_FIELD_UNKNOWN
            && (parameters.pointee.codec_id == AV_CODEC_ID_MPEG2VIDEO || reader.formatName == "dvdvideo")
        if color.needsFrameProbe || needsHDRStaticProbe || needsFieldProbe {
            // In-band HDR metadata or MPEG-2 interlaced field flags can be absent from container headers.
            // Probe at most the first keyframe.
            var firstKeyPackets: [Packet] = []
            for _ in 0..<128 {
                try Task.checkCancellation()
                guard let packet = try reader.readPacket() else { break }
                guard packet.streamIndex == reader.videoStreamIndex else { continue }
                if firstKeyPackets.isEmpty, !packet.isKeyframe { continue }
                firstKeyPackets.append(packet)
                if firstKeyPackets.count >= 4 { break }
            }
            if !firstKeyPackets.isEmpty {
                if let probed = probeFirstDecodedFrame(parameters: parameters, packets: firstKeyPackets) {
                    color = color.filling(from: probed.color)
                    if needsFieldProbe {
                        fieldOrder = probed.fieldOrder
                    }
                }
            }
        }
        let metadata = ColorMetadata(color, chroma: parameters.pointee.chroma_location, depth: depth, dolbyVision: dolbyVision)
        return (metadata, fieldOrder)
    }

    private static func probeFirstDecodedFrame(
        parameters: UnsafePointer<AVCodecParameters>,
        packets: [Packet]
    ) -> (color: VideoColor, fieldOrder: FieldOrder)? {
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id),
              let context = avcodec_alloc_context3(codec) else { return nil }
        var ownedContext: UnsafeMutablePointer<AVCodecContext>? = context
        defer { avcodec_free_context(&ownedContext) }
        guard avcodec_parameters_to_context(context, parameters) >= 0 else { return nil }
        context.pointee.thread_count = 1
        guard avcodec_open2(context, codec, nil) >= 0 else { return nil }
        var ownedFrame = av_frame_alloc()
        defer { av_frame_free(&ownedFrame) }
        guard let frame = ownedFrame else { return nil }

        func extract(_ decoded: UnsafePointer<AVFrame>) -> (VideoColor, FieldOrder) {
            let flags = decoded.pointee.flags
            let order: FieldOrder
            if (flags & AV_FRAME_FLAG_INTERLACED) != 0 {
                order = (flags & AV_FRAME_FLAG_TOP_FIELD_FIRST) != 0 ? .topFirst : .bottomFirst
            } else {
                order = .progressive
            }
            return (VideoColor(frame: decoded), order)
        }

        var ownedPacket = av_packet_alloc()
        defer { av_packet_free(&ownedPacket) }
        guard let avPkt = ownedPacket else { return nil }

        for packet in packets {
            let bytes = packet.data
            guard !bytes.isEmpty, let count = Int32(exactly: bytes.count), av_new_packet(avPkt, count) >= 0 else { continue }
            defer { av_packet_unref(avPkt) }
            bytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    memcpy(avPkt.pointee.data, base, bytes.count)
                }
            }
            avPkt.pointee.pts = packet.rawPTS ?? reel_av_nopts()
            avPkt.pointee.dts = packet.rawDTS ?? reel_av_nopts()
            avPkt.pointee.flags = packet.rawFlags
            guard avcodec_send_packet(context, avPkt) >= 0 else { continue }
            if avcodec_receive_frame(context, frame) >= 0 {
                return extract(frame)
            }
        }
        avcodec_send_packet(context, nil)
        if avcodec_receive_frame(context, frame) >= 0 {
            return extract(frame)
        }
        return nil
    }

    static func pixelCrop(_ parameters: AVCodecParameters) -> PixelCrop {
        guard let side = av_packet_side_data_get(parameters.coded_side_data, parameters.nb_coded_side_data, AV_PKT_DATA_FRAME_CROPPING),
              side.pointee.size >= 16, let bytes = side.pointee.data else { return .zero }
        func inset(_ offset: Int) -> Int {
            Int(UInt32(littleEndian: UnsafeRawPointer(bytes).loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }
        return PixelCrop(top: inset(0), bottom: inset(4), left: inset(8), right: inset(12))
    }

    private static func chapters(_ reader: ReelEngine.MediaSource) throws -> [MediaChapter] {
        guard let context = reader.formatContext, let rawChapters = context.pointee.chapters else { return [] }
        return try (0..<Int(context.pointee.nb_chapters)).compactMap { index in
            try Task.checkCancellation()
            guard let chapter = rawChapters[index]?.pointee, let base = ratio(chapter.time_base) else { return nil }
            let title = av_dict_get(chapter.metadata, "title", nil, 0).map { String(cString: $0.pointee.value) }
            return MediaChapter(
                id: chapter.id, title: title, start: RationalTime(rawPTS: chapter.start, timebase: base),
                end: chapter.end == reel_av_nopts() ? nil : RationalTime(rawPTS: chapter.end, timebase: base)
            )
        }
    }

    private struct Geometry {
        let display: VideoSize
        let sar: Rational
        let dar: Rational

        init(_ video: VideoParameters, crop: PixelCrop) {
            let rawSAR = video.pixelAspect ?? Rational(1, 1)
            sar = rawSAR.num > 0 && rawSAR.den > 0 ? rawSAR : Rational(1, 1)
            let width = max(1, video.width - crop.left - crop.right)
            let height = max(1, video.height - crop.top - crop.bottom)
            let scaled = max(1, Int(av_rescale(Int64(width), Int64(sar.num), Int64(sar.den))))
            let rotated = video.rotation == 90 || video.rotation == 270
            display = rotated ? VideoSize(width: height, height: scaled) : VideoSize(width: scaled, height: height)
            var num: Int32 = 0
            var den: Int32 = 0
            av_reduce(&num, &den, Int64(width) * Int64(sar.num), Int64(height) * Int64(sar.den), Int64(Int32.max))
            dar = rotated ? Rational(den, num) : Rational(num, den)
        }
    }
}
