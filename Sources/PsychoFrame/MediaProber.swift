import CReelDeps
import Foundation
import ReelCore
import ReelEngine

public enum PsychoFrameTools {
    /// Each job owns its demuxer, including its blocking I/O interrupt callback.
    @concurrent
    static func withReader<Result: Sendable>(
        _ source: MediaSource, _ body: @Sendable (ReelEngine.MediaSource) throws -> Result
    ) async throws -> Result {
        let interrupt = ReadInterrupt()
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let reader = try ReelEngine.MediaSource(url: source.url, interrupt: interrupt, trackLog: false)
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

    public static func probe(_ source: MediaSource) async throws -> MediaProbeResult {
        try await MediaProber.probe(source)
    }
}

public enum MediaProber {
    /// Each probe owns a format context and interrupt for the duration of this call.
    @concurrent
    public static func probe(_ source: MediaSource) async throws -> MediaProbeResult {
        try await PsychoFrameTools.withReader(source) { try inspect($0) }
    }

    private static func inspect(_ reader: ReelEngine.MediaSource) throws -> MediaProbeResult {
        guard let index = reader.videoStreamIndex ?? reader.audioStreamIndex,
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
        let color = try video.map { video in
            try videoColor(reader, parameters: stream.codecpar, depth: video.bitDepth, dolbyVision: dolbyVision)
        }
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
            bitDepth: video?.bitDepth, color: color, dolbyVision: dolbyVision,
            fieldOrder: video != nil ? FieldOrder(parameters.field_order) : .progressive,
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
        guard let duration, let rate, rate.isValid else { return nil }
        let base = duration.timebase
        let frames = av_rescale_q(duration.rawPTS, AVRational(num: base.num, den: base.den), AVRational(num: rate.den, den: rate.num))
        return frames > 0 ? frames : nil
    }

    private static func videoColor(
        _ reader: ReelEngine.MediaSource,
        parameters: UnsafePointer<AVCodecParameters>,
        depth: Int,
        dolbyVision: DolbyVisionConfig?
    ) throws -> ColorMetadata {
        var color = VideoColor(codecParameters: parameters)
        let needsHDRStaticProbe = color.isHDR && (color.masteringDisplay == nil || color.contentLightLevel == nil)
        if color.needsFrameProbe || needsHDRStaticProbe {
            // In-band HDR metadata (MDCV/CLL SEI) can be absent from container headers. Probe at most one keyframe.
            for _ in 0..<128 {
                try Task.checkCancellation()
                guard let packet = try reader.readPacket() else { break }
                guard packet.streamIndex == reader.videoStreamIndex, packet.isKeyframe else { continue }
                if let inBand = FormatDescriptionBuilder.probeColor(parameters: parameters, packets: [packet]) {
                    color = color.filling(from: inBand)
                }
                break
            }
        }
        return ColorMetadata(color, chroma: parameters.pointee.chroma_location, depth: depth, dolbyVision: dolbyVision)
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
        guard let context = reader.formatContext else { return [] }
        return try (0..<Int(context.pointee.nb_chapters)).compactMap { index in
            try Task.checkCancellation()
            guard let chapter = context.pointee.chapters[index]?.pointee, let base = ratio(chapter.time_base) else { return nil }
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
            sar = video.pixelAspect ?? Rational(1, 1)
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
